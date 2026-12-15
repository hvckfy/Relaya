using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using uniffi.relaya_core;
using static Relaya.Strings;

namespace Relaya.Platform;

/// Синхронизация на Windows: те же профили и тот же код ядра (git_sync / folder_sync), что на Mac.
/// Профили — %APPDATA%\Relaya\sync-profiles.json, пароль шифрования ключей — Credential Manager.
internal sealed class SyncService
{
    public static SyncService Shared { get; } = new();

    public enum State { Idle, Syncing, Conflict, Failed, CacheRestored }

    internal static bool IsBaselineRecovery(string path) => path.StartsWith(".relaya-recovery/base/ssh/config@", StringComparison.Ordinal);

    private static string FolderConflictMessage(List<SyncConflict> list) => list.Any(c => IsBaselineRecovery(c.path))
        ? L("Повреждена локальная база SSH. Можно отложить обмен или восстановить только базу из общей папки. Рабочие конфиги не изменятся.")
        : L("Конфликт в %@ файл(ах)", list.Count);

    private const string PassphraseAccount = "relaya-sync-keys";
    private static readonly string Support = Data.AppState.Support;
    private static readonly string Store = Path.Combine(Support, "sync-profiles.json");
    private static readonly SyncPaths Paths = new(Data.AppState.SshDir, Support);

    // Таймер автосинхронизации и UI работают в разных потоках: состояния — потокобезопасные,
    // один прогон на профиль (SemaphoreSlim), список профилей меняется под замком, наружу — копия.
    private readonly ConcurrentDictionary<string, (State State, string? Message)> states = new();
    private readonly ConcurrentDictionary<string, List<SyncConflict>> conflicts = new();
    private readonly ConcurrentDictionary<string, SemaphoreSlim> gates = new();
    private readonly object profilesLock = new();
    private readonly List<SyncProfile> profiles = Load();
    private Timer? timer;

    public List<SyncProfile> Profiles { get { lock (profilesLock) return profiles.ToList(); } }

    private readonly ConcurrentDictionary<string, RenamedKey> renamed = new();

    /// Ключи, пришедшие с другой машины под тем же именем, но другие: показываются, пока их не закроют.
    public List<RenamedKey> RenamedKeys => renamed.Values.OrderBy(k => k.name).ToList();

    /// Пропущенные ключи последней синхронизации (нет пароля шифрования или он не подошёл).
    public List<SkippedKey> SkippedKeys { get; private set; } = new();

    public void DismissRenamed(RenamedKey k) => renamed.TryRemove(k.savedAs, out _);

    private SemaphoreSlim Gate(string id) => gates.GetOrAdd(id, _ => new SemaphoreSlim(1, 1));

    /// Состояние профиля изменилось или пришли хосты — UI перерисовывается, список хостов перечитывается.
    public event Action? Changed;
    public event Action? Imported;

    /// Синхронизация хочет удалить элементы — нужен ответ человека (из фонового потока; UI переносит сам).
    public event Action<List<PendingDeletion>>? DeletionsPending;

    /// Синхронизация хочет расширить права агентов — нужен ответ человека (из фонового потока).
    public event Action<List<AgentEscalation>>? AgentEscalationsPending;

    public void ApplyAgentEscalations(bool accept) => RelayaCoreMethods.SyncApplyAgentEscalations(Paths, accept);

    /// Применить подтверждённые удаления (пустой список — оставить все); перед удалением ядро делает бэкап.
    public void ApplyDeletions(List<DeletionKey> confirmed)
    {
        var changed = RelayaCoreMethods.SyncApplyDeletions(Paths, confirmed);
        if (changed.Count > 0) Imported?.Invoke();
    }

    public (State State, string? Message) StateOf(SyncProfile p) => states.GetValueOrDefault(p.id, (State.Idle, null));
    public IReadOnlyList<SyncConflict> ConflictsOf(SyncProfile p) => conflicts.GetValueOrDefault(p.id) ?? new();

    // #32, как на Mac: ключи можно синхронизировать без пароля шифрования — только после явного предупреждения.
    // Флаг — в настройках (это не секрет), ядро получает пустой пароль и шифрует им.
    private const string WithoutPassphraseSetting = "sync.keysWithoutPassword";

    public bool KeysWithoutPassphrase => Platform.Settings.Get(WithoutPassphraseSetting, "0") == "1";

    public bool HasPassphrase => KeysWithoutPassphrase || CredentialStore.Has(PassphraseAccount);

    /// Пароль для ядра: сохранённый; без него — "" при включённом флаге, иначе null (ключи не выгружаются).
    private static string? Passphrase() =>
        CredentialStore.Read(PassphraseAccount) ?? (Platform.Settings.Get(WithoutPassphraseSetting, "0") == "1" ? "" : null);

    /// П3: что последняя выгрузка ключей не смогла отдать (нет пароля, нет файла ключа); держится до следующей.
    public UnexportedKeys Unexported => RelayaCoreMethods.SyncUnexportedKeys(Paths);

    /// Непустой пароль снимает флаг «без пароля».
    public void SetPassphrase(string value)
    {
        if (value.Length == 0) { CredentialStore.Delete(PassphraseAccount); return; }
        CredentialStore.Write(PassphraseAccount, value);
        Platform.Settings.Set(WithoutPassphraseSetting, "0");
    }

    /// Подтверждено предупреждение: синхронизировать ключи без пароля.
    public void SyncKeysWithoutPassphrase()
    {
        CredentialStore.Delete(PassphraseAccount);
        Platform.Settings.Set(WithoutPassphraseSetting, "1");
    }

    public SyncProfile Add()
    {
        SyncProfile p;
        lock (profilesLock)
        {
            p = RelayaCoreMethods.SyncNewProfile(profiles.Count == 0 ? L("Все хосты") : L("Профиль %@", profiles.Count + 1));
            profiles.Add(p);
        }
        Save();
        return p;
    }

    public void Update(SyncProfile p)
    {
        lock (profilesLock)
        {
            var i = profiles.FindIndex(x => x.id == p.id);
            if (i < 0) return;
            profiles[i] = p;
        }
        Save();
        ScheduleAuto();
    }

    public void Remove(string id)
    {
        lock (profilesLock) profiles.RemoveAll(p => p.id == id);
        Save();
    }

    /// Автосинхронизация раз в 10 минут, как на Mac.
    public void ScheduleAuto()
    {
        timer?.Dispose();
        if (!Profiles.Any(p => p.enabled && p.auto)) return;
        timer = new Timer(_ => _ = SyncAll(interactive: false), null, TimeSpan.FromSeconds(5), TimeSpan.FromMinutes(10));
    }

    public async Task SyncAll(bool interactive = true)
    {
        foreach (var p in Profiles.Where(p => p.enabled && (interactive || (p.auto && StateOf(p).State != State.CacheRestored)))) await Sync(p.id);
    }

    public async Task Sync(string id)
    {
        var p = Profiles.FirstOrDefault(x => x.id == id);
        if (p is null || !p.enabled) return;
        if (string.IsNullOrWhiteSpace(p.remote)) { Set(p, State.Failed, p.backend == SyncBackend.Git ? L("Укажите репозиторий.") : L("Укажите папку.")); return; }
        var gate = Gate(id);
        if (!gate.Wait(0)) return; // этот профиль уже синхронизируется
        try { await SyncLocked(p); }
        finally { gate.Release(); }
    }

    private async Task SyncLocked(SyncProfile p)
    {
        Set(p, State.Syncing, null);
        var pass = Passphrase();
        try
        {
            List<SyncItem> imported;
            if (p.backend == SyncBackend.Git)
            {
                var outcome = await Task.Run(() =>
                    RelayaCoreMethods.GitSync(RepoDir(p), p.remote, Environment.MachineName, p, Paths, pass));
                switch (outcome)
                {
                    case SyncOutcome.Conflict c:
                        conflicts[p.id] = c.conflicts.ToList();
                        Set(p, State.Conflict, L("Конфликт в %@ файл(ах)", c.conflicts.Count));
                        return;
                    case SyncOutcome.Synced s: imported = s.imported; break;
                    default: imported = new(); break;
                }
            }
            else
            {
                // Папка «как в git» (C8): конфликты не перетираются, а уходят на выбор человека.
                var outcome = await Task.Run(() =>
                    RelayaCoreMethods.FolderSyncMerge(p, Paths, pass, p.remote, new Dictionary<string, bool>()));
                switch (outcome)
                {
                    case SyncOutcome.Conflict c:
                        conflicts[p.id] = c.conflicts.ToList();
                        Set(p, State.Conflict, FolderConflictMessage(c.conflicts));
                        return;
                    case SyncOutcome.Synced s: imported = s.imported; break;
                    default: imported = new(); break;
                }
            }
            foreach (var k in RelayaCoreMethods.SyncTakeRenamedKeys(Paths)) renamed[k.savedAs] = k;
            // Ключи, которые ядро не смогло расшифровать: нет пароля шифрования или он другой.
            SkippedKeys = RelayaCoreMethods.SyncTakeSkippedKeys(Paths);
            // Массовые удаления с другой машины ядро откладывает до подтверждения человеком.
            if (RelayaCoreMethods.SyncTakePendingDeletions(Paths) is { Count: > 0 } pending) DeletionsPending?.Invoke(pending);
            // S3: расширения прав агентов с другой машины — тоже только с согласия.
            if (RelayaCoreMethods.SyncTakeAgentEscalations(Paths) is { Count: > 0 } escalations) AgentEscalationsPending?.Invoke(escalations);
            Set(p, State.Idle, L("Синхронизировано %@", DateTime.Now.ToString("HH:mm")));
            if (imported.Count > 0) Imported?.Invoke();
        }
        catch (Exception e)
        {
            Set(p, State.Failed, GitHint(e.Message));
        }
    }

    /// Разрешить конфликт целиком: оставить свои файлы или взять с сервера.
    public Task Resolve(string id, bool keepMine) =>
        conflicts.TryGetValue(id, out var list) ? Resolve(id, list.ToDictionary(c => c.path, _ => keepMine)) : Task.CompletedTask;

    /// По файлам: путь → true (оставить мой) / false (взять с другой машины).
    public async Task Resolve(string id, Dictionary<string, bool> choices)
    {
        var p = Profiles.FirstOrDefault(x => x.id == id);
        if (p is null || !conflicts.ContainsKey(id)) return;
        var gate = Gate(id);
        if (!gate.Wait(0)) return;
        var resolved = false;
        Set(p, State.Syncing, null);
        try
        {
            List<SyncItem> imported;
            if (p.backend == SyncBackend.Git)
            {
                imported = await Task.Run(() =>
                    RelayaCoreMethods.GitResolve(RepoDir(p), choices, p, Paths, Passphrase()));
                resolved = true; // git — потом обычная синхронизация (push)
            }
            else
            {
                // Папка: повторный merge с выбором и есть синхронизация.
                var outcome = await Task.Run(() =>
                    RelayaCoreMethods.FolderSyncMerge(p, Paths, Passphrase(), p.remote, choices));
                if (outcome is SyncOutcome.Conflict c)
                {
                    conflicts[id] = c.conflicts.ToList();
                    Set(p, State.Conflict, FolderConflictMessage(c.conflicts));
                    return;
                }
                if (outcome is SyncOutcome.Synced && choices.Keys.Any(IsBaselineRecovery))
                {
                    conflicts.TryRemove(id, out _);
                    Set(p, State.CacheRestored, L("Локальная база SSH восстановлена; повторите синхронизацию."));
                    return;
                }
                imported = outcome is SyncOutcome.Synced s ? s.imported : new();
            }
            conflicts.TryRemove(id, out _);
            Set(p, State.Idle, L("Конфликт разрешён"));
            if (imported.Count > 0) Imported?.Invoke();
        }
        catch (Exception e)
        {
            Set(p, State.Failed, GitHint(e.Message));
        }
        finally { gate.Release(); }
        if (resolved) await Sync(id);
    }

    private static string GitHint(string message) =>
        message.Contains("git:") && (message.Contains("program not found", StringComparison.OrdinalIgnoreCase)
            || message.Contains("cannot find the file", StringComparison.OrdinalIgnoreCase))
            ? Strings.L("Не найден git. Установите Git for Windows (git-scm.com) и перезапустите Relaya.")
            : SshErrors.Describe(message);

    /// П4: в репозитории (git) или папке профиля есть зашифрованные ключи `keys/` с другой машины.
    public static bool RemoteHasKeys(SyncProfile p)
    {
        var dir = p.backend == SyncBackend.Git ? RepoDir(p) : p.remote;
        try { return dir.Length > 0 && Directory.Exists(Path.Combine(dir, "keys")) && Directory.EnumerateFiles(Path.Combine(dir, "keys")).Any(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { return false; }
    }

    private static string RepoDir(SyncProfile p) => Path.Combine(Support, "sync", p.id);

    private void Set(SyncProfile p, State state, string? message)
    {
        states[p.id] = (state, message);
        Changed?.Invoke();
    }

    // --- Хранение профилей ---

    private sealed record Dto(string Id, string Name, int Backend, string Remote, bool AllHosts, List<string> Groups,
        List<string> Hosts, List<int> Items, bool Auto, bool Enabled);

    private static List<SyncProfile> Load()
    {
        try
        {
            if (!File.Exists(Store)) return new();
            return (JsonSerializer.Deserialize<List<Dto>>(File.ReadAllText(Store)) ?? new())
                .Select(d => new SyncProfile(d.Id, d.Name, (SyncBackend)d.Backend, d.Remote,
                    new SyncScope(d.AllHosts, d.Groups, d.Hosts), d.Items.Select(i => (SyncItem)i).ToList(), d.Auto, d.Enabled))
                .ToList();
        }
        catch (Exception) { return new(); }
    }

    private void Save()
    {
        Directory.CreateDirectory(Support);
        var dtos = Profiles.Select(p => new Dto(p.id, p.name, (int)p.backend, p.remote, p.scope.allHosts,
            p.scope.groups, p.scope.hosts, p.items.Select(i => (int)i).ToList(), p.auto, p.enabled));
        AtomicFile.Write(Store, JsonSerializer.Serialize(dtos, new JsonSerializerOptions { WriteIndented = true }));
    }
}
