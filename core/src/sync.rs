//! Личная синхронизация по профилям: git-репозиторий пользователя или папка iCloud Drive.
//! Слияние с удалениями через надгробия (`relaya/deleted.json`): массовые удаления ждут подтверждения пользователя,
//! перед удалением — бэкап с датой. Пароли не синхронизируются; ключи — по выбору, только хостов профиля и зашифрованные.
//! Модель доверия: кто может писать в репозиторий или папку синхронизации, тот управляет синхронизируемыми данными
//! (хосты, сниппеты, туннели, рабочие столы) на всех машинах. Ключи ~/.ssh и локально отредактированное не удаляются.
//! Ключи шифруются так же, как в Swift-версии (PBKDF2-SHA256 → ChaCha20-Poly1305, формат RLYK1) — файлы взаимозаменяемы.

use crate::error::CoreError;
use crate::models::{encode_sorted, try_decode_list, RemoteDesktop, Snippet, Tunnel};
use crate::ssh_config::{aliases, parse_config, split_key_value, Document};
use chacha20poly1305::aead::Aead;
use chacha20poly1305::{ChaCha20Poly1305, Nonce};
use cipher::KeyInit;
use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum SyncItem {
    SshConfig,
    Snippets,
    Tunnels,
    Desktops,
    Agents,
    Keys,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum SyncBackend {
    Git,
    ICloud,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct SyncScope {
    pub all_hosts: bool,
    pub groups: Vec<String>,
    pub hosts: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct SyncProfile {
    pub id: String,
    pub name: String,
    pub backend: SyncBackend,
    pub remote: String,
    pub scope: SyncScope,
    pub items: Vec<SyncItem>,
    pub auto: bool,
    pub enabled: bool,
}

impl SyncProfile {
    /// Сниппеты и права агентов не привязаны к хостам — только для профиля «все хосты».
    pub fn effective_items(&self) -> HashSet<SyncItem> {
        self.items
            .iter()
            .copied()
            .filter(|i| self.scope.all_hosts || !matches!(i, SyncItem::Snippets | SyncItem::Agents))
            .collect()
    }
    fn contains(&self, h: &crate::ssh_config::SshHost) -> bool {
        self.scope.all_hosts
            || self.scope.hosts.contains(&h.alias)
            || h.group.as_ref().map(|g| self.scope.groups.contains(g)).unwrap_or(false)
    }
    fn tracks_local_config(&self, items: &HashSet<SyncItem>) -> bool {
        items.contains(&SyncItem::SshConfig)
            || items.contains(&SyncItem::Tunnels)
            || (!self.scope.all_hosts && items.contains(&SyncItem::Desktops))
    }
    fn needs_export_config(&self, items: &HashSet<SyncItem>) -> bool {
        self.tracks_local_config(items) || items.contains(&SyncItem::Keys)
    }
    fn needs_shared_config(&self, items: &HashSet<SyncItem>) -> bool {
        items.contains(&SyncItem::SshConfig)
            || (!self.scope.all_hosts
                && [SyncItem::Tunnels, SyncItem::Desktops, SyncItem::Keys].iter().any(|item| items.contains(item)))
    }
}

#[uniffi::export]
pub fn sync_new_profile(name: String) -> SyncProfile {
    SyncProfile {
        id: crate::models::new_id(),
        name,
        backend: SyncBackend::Git,
        remote: String::new(),
        scope: SyncScope { all_hosts: true, groups: vec![], hosts: vec![] },
        items: vec![SyncItem::SshConfig, SyncItem::Snippets, SyncItem::Tunnels, SyncItem::Desktops],
        auto: true,
        enabled: true,
    }
}

/// Где лежат локальные файлы: папка `~/.ssh` и папка данных приложения.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncPaths {
    pub ssh: String,
    pub support: String,
}

impl SyncPaths {
    fn config(&self) -> PathBuf {
        Path::new(&self.ssh).join("config")
    }
    fn support(&self, f: &str) -> PathBuf {
        Path::new(&self.support).join(f)
    }
}

fn read(p: &Path) -> Option<Vec<u8>> {
    fs::read(p).ok()
}

fn read_config_bytes(path: &Path) -> Result<Option<Vec<u8>>, CoreError> {
    match fs::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(e)
            if e.kind() == std::io::ErrorKind::NotFound
                && matches!(fs::symlink_metadata(path), Err(e) if e.kind() == std::io::ErrorKind::NotFound) =>
        {
            Ok(None)
        }
        Err(e) => Err(CoreError::Io(format!("{}: {e}", path.display()))),
    }
}

fn read_config(path: &Path) -> Result<Option<String>, CoreError> {
    read_config_bytes(path)?
        .map(|bytes| String::from_utf8(bytes).map_err(|e| CoreError::Io(format!("{}: {e}", path.display()))))
        .transpose()
}

#[cfg(target_os = "macos")]
fn lock_config(paths: &SyncPaths) -> Result<fs::File, CoreError> {
    use std::os::unix::fs::DirBuilderExt;
    fs::DirBuilder::new().recursive(true).mode(0o700).create(&paths.ssh)?;
    let dir = fs::File::open(&paths.ssh)?;
    dir.lock()?;
    Ok(dir)
}

fn validate_host_blocks(text: &str, affected: &HashSet<String>) -> Result<(), CoreError> {
    if affected.is_empty() {
        return Ok(());
    }
    crate::ssh_config::unique_host_blocks(text.lines(), affected)?;
    for line in text.lines() {
        let (key, value) = split_key_value(line.trim());
        if key == "include" {
            return Err(CoreError::Io("Синхронизация хостов остановлена: конфигурация содержит Include".into()));
        }
        if key == "host" {
            let names = aliases(&value);
            let relevant = names.iter().any(|name| affected.contains(&name.to_ascii_lowercase()));
            if relevant && names.iter().any(|name| name.contains(['*', '?', '!'])) {
                return Err(CoreError::Io("Синхронизация хостов остановлена: общий блок содержит шаблон Host".into()));
            }
        }
    }
    Ok(())
}

fn checked_merge(local: &str, incoming: String) -> Result<String, CoreError> {
    let names: HashSet<_> = parse_config(incoming.clone()).into_iter().map(|h| h.alias).collect();
    if names.is_empty() {
        return Ok(local.to_owned());
    }
    let affected: HashSet<_> = names.iter().map(|name| name.to_ascii_lowercase()).collect();
    if parse_config(local.to_owned())
        .iter()
        .any(|h| affected.contains(&h.alias.to_ascii_lowercase()) && !names.contains(&h.alias))
    {
        return Err(CoreError::Io("Синхронизация хостов остановлена: алиас объявлен несколько раз".into()));
    }
    validate_host_blocks(local, &affected)?;
    validate_host_blocks(&incoming, &affected)?;
    Ok(merge_blocks(local, incoming))
}

fn scoped_incoming(
    profile: &SyncProfile,
    local: &str,
    incoming: String,
    incoming_hosts: &[crate::ssh_config::SshHost],
) -> Result<String, CoreError> {
    let (mut inside, mut outside) = (HashSet::new(), HashSet::new());
    for host in parse_config(local.to_owned()) {
        let aliases = if profile.contains(&host) { &mut inside } else { &mut outside };
        aliases.insert(host.alias.to_ascii_lowercase());
    }
    let wanted: Vec<_> = incoming_hosts
        .iter()
        .filter(|h| profile.contains(h) && !h.is_git_service())
        .filter(|h| {
            let alias = h.alias.to_ascii_lowercase();
            // Mixed occurrences stay in the validation set so the import refuses an ambiguous write.
            !outside.contains(&alias) || inside.contains(&alias)
        })
        .map(|h| h.alias.clone())
        .collect();
    let affected = wanted.iter().map(|a| a.to_ascii_lowercase()).collect();
    validate_host_blocks(&incoming, &affected)?;
    validate_host_blocks(local, &affected)?;
    Ok(config_extract(incoming, wanted))
}

fn write_if_changed(dir: &Path, rel: &str, data: &[u8], changed: &mut Vec<String>) -> Result<(), CoreError> {
    let dest = dir.join(rel);
    if read(&dest).as_deref() == Some(data) {
        return Ok(());
    }
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    fs::write(&dest, data)?;
    changed.push(rel.into());
    Ok(())
}

// MARK: - Блоки ~/.ssh/config

/// Только блоки нужных хостов (с `# relaya:`), в порядке файла.
#[uniffi::export]
pub fn config_extract(text: String, aliases_in: Vec<String>) -> String {
    let doc = Document::new(&text);
    let mut sorted = aliases_in.clone();
    sorted.sort();
    let mut taken: Vec<(u32, u32, u32)> = Vec::new();
    for a in sorted {
        if let Some(b) = doc.block(&a) {
            if !taken.iter().any(|t| t.0 == b.start) {
                taken.push((b.start, b.host_line, b.end));
            }
        }
    }
    taken.sort();
    // Из общего блока `Host a b` уходят только выбранные имена: невыбранное не должно попасть в общий файл.
    let blocks: Vec<String> = taken
        .iter()
        .map(|&(s, h, e)| {
            let mut lines = doc.lines[s as usize..e as usize].to_vec();
            let (_, v) = split_key_value(doc.lines[h as usize].trim());
            let names = aliases(&v);
            let chosen: Vec<&String> = names.iter().filter(|n| aliases_in.contains(n)).collect();
            if chosen.len() < names.len() {
                let indent: String = doc.lines[h as usize].chars().take_while(|c| c.is_whitespace()).collect();
                lines[(h - s) as usize] =
                    format!("{indent}Host {}", chosen.iter().map(|n| n.as_str()).collect::<Vec<_>>().join(" "));
            }
            lines.join("\n")
        })
        .collect();
    if blocks.is_empty() {
        String::new()
    } else {
        blocks.join("\n\n") + "\n"
    }
}

/// Убрать `alias` из локального конфига: из общего блока — только имя, свой блок — целиком.
/// Возвращает место, куда встаёт пришедший блок, и вырезанный диапазон (start, len), если строки удалены.
fn take_alias(doc: &mut Document, alias: &str) -> Option<(usize, Option<(usize, usize)>)> {
    let b = doc.block(alias)?;
    let (s, h, e) = (b.start as usize, b.host_line as usize, b.end as usize);
    if b.is_shared {
        let (_, v) = split_key_value(doc.lines[h].trim());
        let rest: Vec<String> = aliases(&v).into_iter().filter(|n| n != alias).collect();
        let indent: String = doc.lines[h].chars().take_while(|c| c.is_whitespace()).collect();
        doc.lines[h] = format!("{indent}Host {}", rest.join(" "));
        Some((e, None))
    } else {
        doc.lines.drain(s..e);
        Some((s, Some((s, e - s))))
    }
}

/// Пришедшие блоки заменяют одноимённые, новые — в конец; остальной файл не меняется.
/// Общие блоки не теряют чужих имён: `Host a` из папки вырезает `a` из локального `Host a b`, а не весь блок.
#[uniffi::export]
pub fn config_merge(local: String, incoming: String) -> String {
    checked_merge(&local, incoming).unwrap_or(local)
}

fn merge_blocks(local: &str, incoming: String) -> String {
    let mut doc = Document::new(local);
    let source = Document::new(&incoming);
    let mut seen = HashSet::new();
    let mut cut_any = false;
    for h in parse_config(incoming.clone()) {
        if seen.contains(&h.alias) {
            continue;
        }
        let Some(b) = source.block(&h.alias) else { continue };
        let block = source.lines[b.start as usize..b.end as usize].to_vec();
        let (_, v) = split_key_value(source.lines[b.host_line as usize].trim());
        let names = aliases(&v);
        let mut pos: Option<usize> = None;
        for a in &names {
            seen.insert(a.clone());
            while let Some((p, cut)) = take_alias(&mut doc, a) {
                if cut.is_some() {
                    cut_any = true;
                }
                if let (Some(cur), Some((start, len))) = (pos.as_mut(), cut) {
                    if start < *cur {
                        *cur -= len.min(*cur - start);
                    }
                }
                pos.get_or_insert(p);
            }
        }
        match pos {
            Some(p) => {
                let mut ins = block;
                if p > 0 && !doc.lines[p - 1].trim().is_empty() {
                    ins.insert(0, String::new());
                }
                if p < doc.lines.len() && !doc.lines[p].trim().is_empty() {
                    ins.push(String::new());
                }
                doc.lines.splice(p..p, ins);
            }
            None => doc.replace_or_append(&h.alias, block),
        }
    }
    // Вырезанный последним блок оставляет пустую строку-разделитель в конце.
    while cut_any && doc.lines.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
        doc.lines.pop();
    }
    doc.text()
}

// MARK: - Выгрузка и загрузка

/// Записать в `dir` то, что относится к профилю. Возвращает изменённые пути.
/// Удалённое на этой машине с прошлой синхронизации уходит из общих файлов и попадает в `relaya/deleted.json`.
#[uniffi::export]
pub fn sync_export(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    dir: String,
) -> Result<Vec<String>, CoreError> {
    let items = profile.effective_items();
    let text = if profile.needs_export_config(&items) {
        read_config(&paths.config())?.unwrap_or_default()
    } else {
        String::new()
    };
    let mut present = HashSet::new();
    let local = collect_items(&profile, &paths, &text, &mut present)?;
    let mut tombs = tombstones::prepare(&profile, &paths, Path::new(&dir), &local, &present)?;
    if items.contains(&SyncItem::SshConfig) && has_dead_hosts(&tombs) {
        let shared = read_config(&Path::new(&dir).join("ssh/config"))?.unwrap_or_default();
        scoped_dead_hosts(&profile, &shared, &tombs)?;
    }
    let mut changed = export_inner(profile.clone(), paths.clone(), passphrase, dir.clone(), text)?;
    tombstones::strip_shared(&profile, Path::new(&dir), &mut tombs, &mut changed)?;
    // Похороненное остаётся в снимке до импорта: если слияние сорвётся, удаление не потеряется.
    tombstones::save_snapshot(&profile, &paths, &local, &tombs)?;
    Ok(changed)
}

fn export_inner(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    dir: String,
    config_text: String,
) -> Result<Vec<String>, CoreError> {
    let dir = Path::new(&dir);
    let items = profile.effective_items();
    let mut changed = Vec::new();
    let hosts: Vec<_> =
        parse_config(config_text.clone()).into_iter().filter(|h| profile.contains(h) && !h.is_git_service()).collect();
    let aliases_set: HashSet<String> = hosts.iter().map(|h| h.alias.clone()).collect();

    // Своё добавляется к тому, что уже в папке, а не заменяет её: Mac без хостов не должен обнулить общий файл.
    if items.contains(&SyncItem::SshConfig) {
        let existing = read_config(&dir.join("ssh/config"))?.unwrap_or_default();
        let affected = aliases_set.iter().map(|a| a.to_ascii_lowercase()).collect();
        validate_host_blocks(&config_text, &affected)?;
        let mine = config_extract(config_text, aliases_set.iter().cloned().collect());
        let merged = if existing.trim().is_empty() { mine } else { checked_merge(&existing, mine)? };
        write_if_changed(dir, "ssh/config", merged.as_bytes(), &mut changed)?;
    }
    if items.contains(&SyncItem::Snippets) {
        if let Ok(j) = fs::read_to_string(paths.support("snippets.json")) {
            let mut list = merged_with_existing(
                dir,
                "relaya/snippets.json",
                try_decode_list::<Snippet>(&j).map_err(|e| broken("snippets.json", e))?,
                |x| x.id.clone(),
            )?;
            list.sort_by(|a, b| a.id.cmp(&b.id));
            write_if_changed(dir, "relaya/snippets.json", encode_sorted(&list).as_bytes(), &mut changed)?;
        }
    }
    if items.contains(&SyncItem::Tunnels) {
        if let Ok(j) = fs::read_to_string(paths.support("tunnels.json")) {
            let mine: Vec<Tunnel> = try_decode_list::<Tunnel>(&j)
                .map_err(|e| broken("tunnels.json", e))?
                .into_iter()
                .filter(|t| aliases_set.contains(&t.host_alias))
                .collect();
            let mut list = merged_with_existing(dir, "relaya/tunnels.json", mine, |x| x.id.clone())?;
            list.sort_by(|a, b| a.id.cmp(&b.id));
            write_if_changed(dir, "relaya/tunnels.json", encode_sorted(&list).as_bytes(), &mut changed)?;
        }
    }
    if items.contains(&SyncItem::Desktops) {
        if let Ok(j) = fs::read_to_string(paths.support("desktops.json")) {
            let mine: Vec<RemoteDesktop> = try_decode_list::<RemoteDesktop>(&j)
                .map_err(|e| broken("desktops.json", e))?
                .into_iter()
                .filter(|d| {
                    profile.scope.all_hosts
                        || d.group.as_ref().map(|g| profile.scope.groups.contains(g)).unwrap_or(false)
                        || d.via_ssh_host.as_ref().map(|v| aliases_set.contains(v)).unwrap_or(false)
                })
                .collect();
            let mut list = merged_with_existing(dir, "relaya/desktops.json", mine, |x| x.id.clone())?;
            list.sort_by(|a, b| a.id.cmp(&b.id));
            write_if_changed(dir, "relaya/desktops.json", encode_sorted(&list).as_bytes(), &mut changed)?;
        }
    }
    if items.contains(&SyncItem::Agents) {
        // Своё сливается с общим по хостам; временный доступ (grants) в общий файл не попадает.
        if let Some(d) = read(&paths.support("mcp.json")) {
            let mine: crate::mcp::McpPolicy = serde_json::from_slice(&d).map_err(|e| broken("mcp.json", e.into()))?;
            let mut out = match read(&dir.join("relaya/mcp.json")) {
                Some(s) => crate::mcp::mcp_policy_merge(
                    serde_json::from_slice(&s).map_err(|e| broken_shared("mcp.json", e.into()))?,
                    mine,
                ),
                None => mine,
            };
            out.grants = None;
            write_if_changed(dir, "relaya/mcp.json", encode_sorted(&out).as_bytes(), &mut changed)?;
        }
    }
    if items.contains(&SyncItem::Keys) {
        // `~` раскрывается через папку .ssh из SyncPaths (на Windows HOME обычно не задан), разделители и регистр — как у Windows.
        let mut named = HashSet::new();
        let mut defaults = false;
        for h in &hosts {
            let files: Vec<String> = if h.identity_files.is_empty() {
                h.identity_file.clone().into_iter().collect()
            } else {
                h.identity_files.clone()
            };
            // Без IdentityFile ssh пробует ключи по умолчанию — их и выгружаем, если они есть.
            defaults |= files.is_empty();
            named.extend(files.iter().map(|p| key_path_norm(&paths.ssh, p)));
        }
        let mut used = named.clone();
        if defaults {
            used.extend(DEFAULT_KEYS.iter().map(|k| key_path_norm(&paths.ssh, &format!("~/.ssh/{k}"))));
        }
        let mut missing: Vec<String> =
            named.iter().filter(|p| !Path::new(p.as_str()).is_file()).map(|p| base_name(p).to_string()).collect();
        missing.sort();
        let no_passphrase = passphrase.is_none() && !used.is_empty();
        if let Some(pass) = passphrase {
            changed.extend(keys_export(&paths.ssh, &pass, Some(&used), dir)?);
        }
        remember_unexported(&paths, UnexportedKeys { no_passphrase, missing })?;
    } else {
        remember_unexported(&paths, UnexportedKeys::default())?;
    }
    Ok(changed)
}

/// Список в папке + свои элементы (свои заменяют одноимённые по id): выгрузка ничего не удаляет из общего.
fn merged_with_existing<T>(dir: &Path, rel: &str, mine: Vec<T>, id: impl Fn(&T) -> String) -> Result<Vec<T>, CoreError>
where
    T: for<'de> Deserialize<'de> + Clone,
{
    let mut out: Vec<T> = match fs::read_to_string(dir.join(rel)) {
        Ok(s) => try_decode_list(&s).map_err(|e| broken(rel, e))?,
        Err(_) => Vec::new(),
    };
    for item in mine {
        match out.iter().position(|o| id(o) == id(&item)) {
            Some(i) => out[i] = item,
            None => out.push(item),
        }
    }
    Ok(out)
}

/// Файл не читается: синхронизация останавливается и ничего не перезаписывает.
fn broken(name: &str, e: CoreError) -> CoreError {
    CoreError::Json(format!("{name} повреждён, синхронизация остановлена: {e}"))
}

/// То же для файла в папке или репозитории синхронизации (отдельный ключ локализации).
fn broken_shared(name: &str, e: CoreError) -> CoreError {
    CoreError::Json(format!("{name} в папке синхронизации повреждён, синхронизация остановлена: {e}"))
}

/// Влить в локальные файлы содержимое `dir`. Возвращает изменившиеся пункты.
/// Надгробия из `relaya/deleted.json` удаляют локальные элементы, которые не правились с прошлой синхронизации.
#[uniffi::export]
pub fn sync_import(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    dir: String,
) -> Result<Vec<SyncItem>, CoreError> {
    let tombs = tombstones::load(Path::new(&dir))?;
    let mut changed = import_inner(profile.clone(), paths.clone(), passphrase, dir, &tombs)?;
    for item in tombstones::apply_locally(&profile, &paths, &tombs)? {
        if !changed.contains(&item) {
            changed.push(item);
        }
    }
    tombstones::save_snapshot(&profile, &paths, &local_items(&profile, &paths)?, &[])?;
    Ok(changed)
}

fn import_inner(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    dir: String,
    tombs: &[Tombstone],
) -> Result<Vec<SyncItem>, CoreError> {
    let dir = Path::new(&dir);
    let items = profile.effective_items();
    let mut changed = Vec::new();
    // Общий конфиг из репозитория читается и разбирается один раз (Я-2), а не в трёх местах.
    let incoming_config =
        if profile.needs_shared_config(&items) { read_config(&dir.join("ssh/config"))? } else { None };
    let incoming_hosts = incoming_config.clone().map(parse_config).unwrap_or_default();

    if profile.tracks_local_config(&items) {
        let merge_hosts = items.contains(&SyncItem::SshConfig) && incoming_config.is_some();
        #[cfg(target_os = "macos")]
        let _guard = if merge_hosts { Some(lock_config(&paths)?) } else { None };
        let local = read_config(&paths.config())?.unwrap_or_default();
        if items.contains(&SyncItem::SshConfig) && has_dead_hosts(tombs) {
            scoped_dead_hosts(&profile, &local, tombs)?;
        }
        if let Some(incoming) = incoming_config.filter(|_| merge_hosts) {
            // Профиль «группа work» не должен приносить чужие хосты из общего файла.
            let incoming = if profile.scope.all_hosts {
                incoming
            } else {
                scoped_incoming(&profile, &local, incoming, &incoming_hosts)?
            };
            // UseKeychain с Mac ломает ssh на Windows и Linux — там конфиг получает IgnoreUnknown.
            let merged = if !profile.scope.all_hosts && incoming.is_empty() {
                local.clone()
            } else {
                crate::ssh_config::config_for_platform(
                    checked_merge(&local, incoming)?,
                    crate::ssh_config::ConfigPlatform::current(),
                )
            };
            if merged != local {
                fs::create_dir_all(&paths.ssh)?;
                // Без копии конфиг не меняем: ошибка бэкапа прерывает импорт.
                if paths.config().exists() {
                    let bak = Path::new(&paths.ssh).join("config.bak");
                    fs::copy(paths.config(), &bak).map_err(|e| CoreError::Io(format!("config.bak: {e}")))?;
                    set_private(&bak)?;
                }
                write_private_atomic(&paths.config(), merged.as_bytes())?;
                changed.push(SyncItem::SshConfig);
            }
        }
    }
    if items.contains(&SyncItem::Snippets)
        && merge_list_where::<Snippet>(
            &dir.join("relaya/snippets.json"),
            &paths.support("snippets.json"),
            |x| x.id.clone(),
            |_| true,
        )?
    {
        changed.push(SyncItem::Snippets);
    }
    // Хосты профиля по общему файлу: туннели и рабочие столы чужих хостов не приходят.
    let scoped: HashSet<String> =
        incoming_hosts.iter().filter(|h| profile.contains(h)).map(|h| h.alias.clone()).collect();
    let all = profile.scope.all_hosts;
    if items.contains(&SyncItem::Tunnels)
        && merge_list_where::<Tunnel>(
            &dir.join("relaya/tunnels.json"),
            &paths.support("tunnels.json"),
            |x| x.id.clone(),
            |t| all || scoped.contains(&t.host_alias),
        )?
    {
        changed.push(SyncItem::Tunnels);
    }
    if items.contains(&SyncItem::Desktops)
        && merge_list_where::<RemoteDesktop>(
            &dir.join("relaya/desktops.json"),
            &paths.support("desktops.json"),
            |x| x.id.clone(),
            |d| {
                all || d.group.as_ref().map(|g| profile.scope.groups.contains(g)).unwrap_or(false)
                    || d.via_ssh_host.as_ref().map(|v| scoped.contains(v)).unwrap_or(false)
            },
        )?
    {
        changed.push(SyncItem::Desktops);
    }
    if items.contains(&SyncItem::Agents) {
        // Слияние, а не замена: пришедшие режимы хостов и правила добавляются, свои глобальные переключатели и
        // временный доступ остаются (mcp_policy_merge). Нечитаемый файл — синхронизация останавливается.
        // Расширение прав (хост строже → мягче, новое allow-правило) не применяется молча: оно ждёт подтверждения
        // (`sync_take_agent_escalations` / `sync_apply_agent_escalations`), остальное сливается сразу.
        if let Some(d) = read(&dir.join("relaya/mcp.json")) {
            let theirs: crate::mcp::McpPolicy =
                serde_json::from_slice(&d).map_err(|e| broken_shared("mcp.json", e.into()))?;
            let local = read(&paths.support("mcp.json"));
            let base = match &local {
                Some(l) => serde_json::from_slice(l).map_err(|e| broken("mcp.json", e.into()))?,
                None => crate::mcp::McpPolicy { enabled: false, ..Default::default() },
            };
            let (safe, escalations) = agents::split(&base, theirs, &agents::declined(&paths));
            let merged = crate::mcp::mcp_policy_merge(base, safe);
            agents::store_pending(&paths, &escalations)?;
            let bytes = encode_sorted(&merged).into_bytes();
            if local.as_deref() != Some(bytes.as_slice()) {
                fs::create_dir_all(&paths.support)?;
                write_atomic(&paths.support("mcp.json"), &bytes)?;
                changed.push(SyncItem::Agents);
            }
        }
    }
    if items.contains(&SyncItem::Keys) {
        // Только ключи, которыми пользуются хосты профиля (по имени файла внутри .ssh).
        let only: Option<HashSet<String>> = (!all).then(|| {
            incoming_hosts
                .iter()
                .filter(|h| scoped.contains(&h.alias))
                .flat_map(|h| h.identity_files.iter())
                .filter_map(|p| p.replace('\\', "/").rsplit('/').next().map(str::to_string))
                .collect()
        });
        let (added, renamed, skipped) = keys_import(&paths.ssh, passphrase.as_deref(), dir, only.as_ref())?;
        if !added.is_empty() {
            changed.push(SyncItem::Keys);
        }
        if !renamed.is_empty() {
            remember_renamed(&paths, renamed);
        }
        remember_skipped(&paths, skipped);
    }
    Ok(changed)
}

/// Пришедшие элементы заменяют свои по id, новые добавляются, остальные остаются.
fn merge_list_where<T>(
    incoming: &Path,
    local: &Path,
    id: impl Fn(&T) -> String,
    keep: impl Fn(&T) -> bool,
) -> Result<bool, CoreError>
where
    T: Serialize + for<'de> Deserialize<'de> + PartialEq + Clone,
{
    let Ok(j) = fs::read_to_string(incoming) else { return Ok(false) };
    let name = incoming.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
    let theirs: Vec<T> =
        try_decode_list::<T>(&j).map_err(|e| broken_shared(&name, e))?.into_iter().filter(|x| keep(x)).collect();
    let mut mine: Vec<T> = match fs::read_to_string(local) {
        Ok(s) => match try_decode_list(&s) {
            Ok(v) => v,
            Err(e) => {
                // Свой файл не читается — копия рядом, сам файл не трогаем.
                let _ = fs::copy(local, local.with_extension("json.bak"));
                return Err(broken(&name, e));
            }
        },
        Err(_) => Vec::new(),
    };
    let mut changed = false;
    for item in theirs {
        match mine.iter().position(|m| id(m) == id(&item)) {
            Some(i) => {
                if mine[i] != item {
                    mine[i] = item;
                    changed = true
                }
            }
            None => {
                mine.push(item);
                changed = true
            }
        }
    }
    if changed {
        if let Some(p) = local.parent() {
            fs::create_dir_all(p)?;
        }
        fs::write(local, encode_sorted(&mine))?;
    }
    Ok(changed)
}
/// Временный файл рядом → права 0600 → rename: ssh никогда не прочтёт половину конфига, а ключ не будет открыт.
pub(crate) fn write_private_atomic(dest: &Path, data: &[u8]) -> Result<(), CoreError> {
    let tmp = dest
        .with_file_name(format!(".{}.relaya-tmp", dest.file_name().map(|n| n.to_string_lossy()).unwrap_or_default()));
    fs::write(&tmp, data)?;
    if let Err(e) = set_private(&tmp) {
        let _ = fs::remove_file(&tmp);
        return Err(e);
    }
    if let Err(e) = fs::rename(&tmp, dest) {
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    Ok(())
}

/// Только владелец: на Unix 0600. Ошибка — не молча: ключ с открытыми правами ssh откажется читать.
#[cfg(unix)]
fn set_private(p: &Path) -> Result<(), CoreError> {
    use std::os::unix::fs::PermissionsExt;
    fs::set_permissions(p, fs::Permissions::from_mode(0o600))?;
    Ok(())
}

/// Windows: DACL без наследования — полный доступ только владельцу и SYSTEM, как ждёт OpenSSH-Windows
/// (иначе ключ наследует ACL папки и ssh отвечает «UNPROTECTED PRIVATE KEY FILE»).
#[cfg(windows)]
fn set_private(p: &Path) -> Result<(), CoreError> {
    crate::win_acl::owner_only(p).map_err(|e| CoreError::Io(format!("{}: {e}", p.display())))
}
#[cfg(not(any(unix, windows)))]
fn set_private(_p: &Path) -> Result<(), CoreError> {
    Ok(())
}

// MARK: - Ключи

const MAGIC: &[u8] = b"RLYK1";
const MIN_ROUNDS: u32 = 10_000;
const MAX_ROUNDS: u32 = 5_000_000;

fn derive_cipher(pass: &str, salt: &[u8], rounds: u32) -> ChaCha20Poly1305 {
    let mut key = zeroize::Zeroizing::new([0u8; 32]);
    pbkdf2::pbkdf2_hmac::<sha2::Sha256>(pass.as_bytes(), salt, rounds, &mut key[..]);
    ChaCha20Poly1305::new((&*key).into())
}

/// RLYK1 · соль 16 · итерации (u32 BE) · nonce 12 · шифртекст+тег.
#[uniffi::export]
pub fn key_encrypt(data: Vec<u8>, passphrase: String, rounds: u32) -> Vec<u8> {
    let salt: [u8; 16] = rand::random();
    let nonce: [u8; 12] = rand::random();
    let cipher = derive_cipher(&passphrase, &salt, rounds);
    let sealed = cipher.encrypt((&nonce).into(), data.as_slice()).expect("encrypt");
    [MAGIC, &salt, &rounds.to_be_bytes(), &nonce, &sealed].concat()
}

#[uniffi::export]
pub fn key_decrypt(blob: Vec<u8>, passphrase: String) -> Result<Vec<u8>, CoreError> {
    if blob.len() <= 5 + 16 + 4 + 28 || &blob[..5] != MAGIC {
        return Err(CoreError::Decrypt);
    }
    let salt = &blob[5..21];
    let rounds = u32::from_be_bytes(blob[21..25].try_into().unwrap());
    // Число итераций берётся из файла: без границ чужой файл подвесил бы расшифровку (или ослабил ключ).
    if !(MIN_ROUNDS..=MAX_ROUNDS).contains(&rounds) {
        return Err(CoreError::Decrypt);
    }
    let cipher = derive_cipher(&passphrase, salt, rounds);
    let nonce = <&Nonce>::try_from(&blob[25..37]).map_err(|_| CoreError::Decrypt)?;
    cipher.decrypt(nonce, &blob[37..]).map_err(|_| CoreError::Decrypt)
}

/// Путь ключа для сравнения: `~/.ssh/x` и `~\\.ssh\\x` → `<ssh>/x`, `\\` → `/`, на Windows без учёта регистра.
fn key_path_norm(ssh: &str, p: &str) -> String {
    let p = p.trim().trim_matches('"').replace('\\', "/");
    let ssh = ssh.replace('\\', "/").trim_end_matches('/').to_string();
    let full = if let Some(rest) = p.strip_prefix("~/.ssh/") {
        format!("{ssh}/{rest}")
    } else if let Some(rest) = p.strip_prefix("~/") {
        format!("{}/{rest}", ssh.rsplit_once('/').map(|x| x.0).unwrap_or(""))
    } else {
        p
    };
    if cfg!(windows) {
        full.to_lowercase()
    } else {
        full
    }
}

fn keys_export(ssh: &str, pass: &str, only: Option<&HashSet<String>>, dir: &Path) -> Result<Vec<String>, CoreError> {
    let keys_dir = dir.join("keys");
    let mut changed = Vec::new();
    let Ok(entries) = fs::read_dir(ssh) else { return Ok(changed) };
    let files: Vec<String> = entries.filter_map(|e| e.ok()?.file_name().into_string().ok()).collect();
    // С фильтром — любой файл из IdentityFile (.pub рядом не обязателен); без фильтра — файлы с парой .pub.
    let mut bases: Vec<String> = match only {
        Some(_) => files.iter().filter(|n| !n.ends_with(".pub")).cloned().collect(),
        None => files.iter().filter_map(|n| n.strip_suffix(".pub")).map(String::from).collect(),
    };
    bases.sort();
    for base in bases {
        let name = format!("{base}.pub");
        let private = Path::new(ssh).join(&base);
        if !private.is_file() {
            continue;
        }
        if let Some(only) = only {
            if !only.contains(&key_path_norm(ssh, &private.to_string_lossy())) {
                continue;
            }
        }
        let Some(key) = read(&private) else { continue };
        fs::create_dir_all(&keys_dir)?;
        let out = keys_dir.join(format!("{base}.relaya-key"));
        if let Some(existing) = read(&out) {
            if key_decrypt(existing, pass.into()).ok().as_deref() == Some(key.as_slice()) {
                continue;
            }
        }
        fs::write(&out, key_encrypt(key, pass.into(), 600_000))?;
        let public = Path::new(ssh).join(&name);
        if public.exists() {
            fs::copy(public, keys_dir.join(&name))?;
        }
        changed.push(format!("keys/{base}"));
    }
    Ok(changed)
}

/// Ключи, которые ssh пробует без IdentityFile (порядок OpenSSH не важен: выгружаются все, что есть).
const DEFAULT_KEYS: &[&str] = &["id_rsa", "id_ecdsa", "id_ecdsa_sk", "id_ed25519", "id_ed25519_sk", "id_dsa"];

fn base_name(p: &str) -> &str {
    p.rsplit('/').next().unwrap_or(p)
}

/// Что последняя выгрузка не смогла отдать в синхронизацию: нет пароля шифрования ключей или файла ключа
/// из IdentityFile нет на этой машине. Пусто — всё выгружено (или ключи не синхронизируются).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct UnexportedKeys {
    pub no_passphrase: bool,
    pub missing: Vec<String>,
}

fn unexported_file(paths: &SyncPaths) -> PathBuf {
    paths.support("sync-unexported-keys.json")
}

fn remember_unexported(paths: &SyncPaths, state: UnexportedKeys) -> Result<(), CoreError> {
    if state == UnexportedKeys::default() {
        match fs::remove_file(unexported_file(paths)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => return Ok(()),
        }
    }
    fs::create_dir_all(&paths.support)?;
    fs::write(unexported_file(paths), encode_sorted(&state))?;
    Ok(())
}

/// Итог последней выгрузки ключей (`sync_export` / `git_sync`): клиент показывает «ключи не выгружены».
/// Состояние держится до следующей выгрузки.
#[uniffi::export]
pub fn sync_unexported_keys(paths: SyncPaths) -> UnexportedKeys {
    fs::read_to_string(unexported_file(&paths)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
}

/// Ключ из синхронизации не встал под своим именем: там уже лежит другой ключ.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct RenamedKey {
    pub name: String,
    pub saved_as: String,
}

/// Итог импорта ключей: добавленные, переименованные (одноимённый другой ключ) и пропущенные.
type KeysImport = (Vec<String>, Vec<RenamedKey>, Vec<SkippedKey>);

/// Почему ключ из синхронизации не попал в ~/.ssh.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize, uniffi::Enum)]
#[serde(rename_all = "camelCase")]
pub enum KeySkipReason {
    NoPassphrase,
    WrongPassphrase,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct SkippedKey {
    pub name: String,
    pub reason: KeySkipReason,
}

fn keys_import(
    ssh: &str,
    pass: Option<&str>,
    dir: &Path,
    only: Option<&HashSet<String>>,
) -> Result<KeysImport, CoreError> {
    let keys_dir = dir.join("keys");
    let (mut added, mut renamed, mut skipped) = (Vec::new(), Vec::new(), Vec::new());
    let Ok(entries) = fs::read_dir(&keys_dir) else { return Ok((added, renamed, skipped)) };
    let mut names: Vec<String> =
        entries.filter_map(|e| e.ok()?.file_name().into_string().ok()).filter(|n| n.ends_with(".relaya-key")).collect();
    names.sort();
    for name in names {
        let base = name.trim_end_matches(".relaya-key").to_string();
        if let Some(only) = only {
            if !only.contains(&base) {
                continue;
            }
        }
        // Без пароля или с неверным паролем ключ пропускается, остальное импортируется; клиент узнаёт об этом.
        let Some(pass) = pass else {
            if !Path::new(ssh).join(&base).exists() {
                skipped.push(SkippedKey { name: base, reason: KeySkipReason::NoPassphrase });
            }
            continue;
        };
        let key = match key_decrypt(fs::read(keys_dir.join(&name))?, pass.into()) {
            Ok(k) => k,
            Err(CoreError::Decrypt) => {
                skipped.push(SkippedKey { name: base, reason: KeySkipReason::WrongPassphrase });
                continue;
            }
            Err(e) => return Err(e),
        };
        let mut target = base.clone();
        let dest_of = |t: &str| Path::new(ssh).join(t);
        if let Some(existing) = read(&dest_of(&target)) {
            if existing == key {
                continue;
            }
            // Одноимённый, но другой ключ: свой не трогаем, пришедший кладём рядом и сообщаем клиенту.
            target = format!("{base}.from-sync");
            let mut n = 2;
            while let Some(e) = read(&dest_of(&target)) {
                if e == key {
                    break;
                }
                target = format!("{base}.from-sync-{n}");
                n += 1;
            }
            if read(&dest_of(&target)).as_deref() == Some(key.as_slice()) {
                continue;
            }
            renamed.push(RenamedKey { name: base.clone(), saved_as: target.clone() });
        }
        fs::create_dir_all(ssh)?;
        write_private_atomic(&dest_of(&target), &key)?;
        if let Some(p) = read(&keys_dir.join(format!("{base}.pub"))) {
            let _ = fs::write(Path::new(ssh).join(format!("{target}.pub")), p);
        }
        added.push(target);
    }
    Ok((added, renamed, skipped))
}

fn warnings_file(paths: &SyncPaths) -> PathBuf {
    paths.support("sync-warnings.json")
}
fn skipped_file(paths: &SyncPaths) -> PathBuf {
    paths.support("sync-skipped-keys.json")
}

/// Последний импорт заменяет список: ключ, который потом импортировался, из него уходит.
fn remember_skipped(paths: &SyncPaths, skipped: Vec<SkippedKey>) {
    if skipped.is_empty() {
        let _ = fs::remove_file(skipped_file(paths));
        return;
    }
    let _ = fs::create_dir_all(&paths.support);
    let _ = fs::write(skipped_file(paths), encode_sorted(&skipped));
}

/// Пропустил ли последний импорт ключ из-за неверного пароля (список не забирается — его ещё покажет клиент).
fn wrong_passphrase_skipped(paths: &SyncPaths) -> bool {
    fs::read_to_string(skipped_file(paths))
        .ok()
        .and_then(|s| serde_json::from_str::<Vec<SkippedKey>>(&s).ok())
        .is_some_and(|l| l.iter().any(|k| k.reason == KeySkipReason::WrongPassphrase))
}

/// Ключи, которые последний импорт не смог положить в ~/.ssh: нет пароля шифрования ключей или он неверный.
/// Хосты с этими IdentityFile уже пришли — клиент показывает предупреждение. Список отдаётся один раз.
#[uniffi::export]
pub fn sync_take_skipped_keys(paths: SyncPaths) -> Vec<SkippedKey> {
    let list =
        fs::read_to_string(skipped_file(&paths)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default();
    let _ = fs::remove_file(skipped_file(&paths));
    list
}

fn remember_renamed(paths: &SyncPaths, mut renamed: Vec<RenamedKey>) {
    let mut all: Vec<RenamedKey> =
        fs::read_to_string(warnings_file(paths)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default();
    all.append(&mut renamed);
    let _ = fs::create_dir_all(&paths.support);
    let _ = fs::write(warnings_file(paths), encode_sorted(&all));
}

/// Ключи, переименованные при импорте с прошлого вызова (git_sync, folder_sync_merge, sync_import), — показать
/// пользователю один раз: `id_ed25519` из синхронизации лежит как `id_ed25519.from-sync`.
#[uniffi::export]
pub fn sync_take_renamed_keys(paths: SyncPaths) -> Vec<RenamedKey> {
    let list =
        fs::read_to_string(warnings_file(&paths)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default();
    let _ = fs::remove_file(warnings_file(&paths));
    list
}

/// Расширение прав агентов, пришедшее с синхронизацией: режим хоста мягче своего или новое allow-правило.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
pub struct AgentEscalation {
    pub host: String,
    /// Для смены режима: было (свой режим хоста или режим по умолчанию) и станет.
    pub from: Option<crate::mcp::McpMode>,
    pub to: Option<crate::mcp::McpMode>,
    /// Для allow-правила: шаблон команды.
    pub rule: Option<String>,
}

/// Расширения прав агентов, ждущие подтверждения. Список остаётся до `sync_apply_agent_escalations`.
#[uniffi::export]
pub fn sync_take_agent_escalations(paths: SyncPaths) -> Vec<AgentEscalation> {
    agents::pending(&paths)
}

/// Применить (`accept`) или отклонить все ждущие расширения. Отклонённые не спрашиваются снова, пока не изменятся.
#[uniffi::export]
pub fn sync_apply_agent_escalations(paths: SyncPaths, accept: bool) -> Result<(), CoreError> {
    agents::apply(&paths, accept)
}

mod agents {
    use super::*;
    use crate::mcp::{McpMode, McpPolicy};

    fn rank(m: McpMode) -> u8 {
        match m {
            McpMode::Off => 0,
            McpMode::ReadOnly => 1,
            McpMode::Confirm => 2,
            McpMode::Trusted => 3,
        }
    }
    fn pending_file(p: &SyncPaths) -> PathBuf {
        p.support("sync-pending-agents.json")
    }
    fn declined_file(p: &SyncPaths) -> PathBuf {
        p.support("sync-declined-agents.json")
    }

    fn load(path: &Path) -> Vec<AgentEscalation> {
        fs::read_to_string(path).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
    }
    pub(super) fn declined(p: &SyncPaths) -> Vec<AgentEscalation> {
        load(&declined_file(p))
    }
    pub(super) fn pending(p: &SyncPaths) -> Vec<AgentEscalation> {
        load(&pending_file(p))
    }

    /// Делит пришедшую политику на безопасную часть и расширения прав относительно `local`.
    /// grants (временный доступ) сейчас не синхронизируются вовсе (mcp_policy_merge их не берёт). Если это изменится,
    /// новый или более длинный grant здесь обязан считаться расширением прав и идти на подтверждение.
    pub(super) fn split(
        local: &McpPolicy,
        mut theirs: McpPolicy,
        declined: &[AgentEscalation],
    ) -> (McpPolicy, Vec<AgentEscalation>) {
        let mut out = Vec::new();
        let mut hosts: Vec<_> = theirs.hosts.drain().collect();
        hosts.sort_by(|a, b| a.0.cmp(&b.0));
        for (host, to) in hosts {
            let from = *local.hosts.get(&host).unwrap_or(&local.default_mode);
            if rank(to) > rank(from) {
                let e = AgentEscalation { host: host.clone(), from: Some(from), to: Some(to), rule: None };
                if !declined.contains(&e) {
                    out.push(e);
                }
            } else {
                theirs.hosts.insert(host, to);
            }
        }
        if let Some(allow) = theirs.allow.take() {
            let mut keys: Vec<_> = allow.into_iter().collect();
            keys.sort_by(|a, b| a.0.cmp(&b.0));
            for (host, rules) in keys {
                let have = local.allow.as_ref().and_then(|m| m.get(&host)).cloned().unwrap_or_default();
                for r in rules.into_iter().filter(|r| !have.contains(r)) {
                    let e = AgentEscalation { host: host.clone(), from: None, to: None, rule: Some(r) };
                    if !declined.contains(&e) && !out.contains(&e) {
                        out.push(e);
                    }
                }
            }
        }
        (theirs, out)
    }

    pub(super) fn store_pending(p: &SyncPaths, list: &[AgentEscalation]) -> Result<(), CoreError> {
        if list.is_empty() {
            let _ = fs::remove_file(pending_file(p));
            return Ok(());
        }
        fs::create_dir_all(&p.support)?;
        write_atomic(&pending_file(p), encode_sorted(&list).as_bytes())?;
        Ok(())
    }

    pub(super) fn apply(p: &SyncPaths, accept: bool) -> Result<(), CoreError> {
        let list = pending(p);
        if list.is_empty() {
            return Ok(());
        }
        if accept {
            let path = p.support("mcp.json");
            let mut policy: McpPolicy = match read(&path) {
                Some(d) => serde_json::from_slice(&d).map_err(|e| broken("mcp.json", e.into()))?,
                None => McpPolicy { enabled: false, ..Default::default() },
            };
            for e in &list {
                if let Some(to) = e.to {
                    policy.hosts.insert(e.host.clone(), to);
                }
                if let Some(r) = &e.rule {
                    let rules = policy.allow.get_or_insert_with(Default::default).entry(e.host.clone()).or_default();
                    if !rules.contains(r) {
                        rules.push(r.clone());
                    }
                }
            }
            write_atomic(&path, encode_sorted(&policy).as_bytes())?;
        } else {
            let mut all = declined(p);
            all.extend(list);
            write_atomic(&declined_file(p), encode_sorted(&all).as_bytes())?;
        }
        let _ = fs::remove_file(pending_file(p));
        Ok(())
    }
}

// MARK: - Git

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct SyncConflict {
    pub path: String,
    pub mine: String,
    pub theirs: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Enum)]
pub enum SyncOutcome {
    UpToDate,
    Synced { pulled: bool, imported: Vec<SyncItem> },
    Conflict { conflicts: Vec<SyncConflict> },
}

const BRANCH: &str = "main";

/// Ошибка git: весь значимый вывод (ssh пишет причину не в последней строке) — клиенты объясняют его через ssh_explain
/// на языке интерфейса.
fn git_error(text: &str) -> String {
    let t = text.trim();
    if t.is_empty() {
        "git".into()
    } else {
        t.to_string()
    }
}

struct Git {
    repo: PathBuf,
}

impl Git {
    fn run(&self, args: &[&str], allow_failure: bool) -> Result<std::process::Output, CoreError> {
        let out = crate::command("git")
            // S-GIT-1/3: транспорты ext:: и fd:: запускают команды, file — только по явному адресу пользователя;
            // защита от путей .git под HFS/NTFS и без символических ссылок из чужого репозитория.
            .args([
                "-c",
                "commit.gpgsign=false",
                "-c",
                "core.hooksPath=/dev/null",
                "-c",
                "protocol.ext.allow=never",
                "-c",
                "protocol.fd.allow=never",
                "-c",
                "protocol.file.allow=user",
                "-c",
                "core.protectHFS=true",
                "-c",
                "core.protectNTFS=true",
                "-c",
                "core.symlinks=false",
                "-C",
            ])
            .arg(&self.repo)
            .args(args)
            .env("GIT_SSH_COMMAND", "ssh -o BatchMode=yes -o ConnectTimeout=15")
            .env("GIT_TERMINAL_PROMPT", "0")
            .env("GIT_AUTHOR_NAME", "Relaya")
            .env("GIT_AUTHOR_EMAIL", "relaya@localhost")
            .env("GIT_COMMITTER_NAME", "Relaya")
            .env("GIT_COMMITTER_EMAIL", "relaya@localhost")
            .output()
            .map_err(|e| CoreError::Git(format!("git: {e}")))?;
        if !out.status.success() && !allow_failure {
            let text = format!("{}{}", String::from_utf8_lossy(&out.stderr), String::from_utf8_lossy(&out.stdout));
            return Err(CoreError::Git(git_error(&text)));
        }
        Ok(out)
    }
    fn ok(&self, args: &[&str]) -> bool {
        self.run(args, true).map(|o| o.status.success()).unwrap_or(false)
    }
    fn stdout(&self, args: &[&str]) -> Result<String, CoreError> {
        Ok(String::from_utf8_lossy(&self.run(args, false)?.stdout).into_owned())
    }
    fn remote_has_branch(&self) -> bool {
        self.ok(&["rev-parse", "--verify", "-q", &format!("origin/{BRANCH}")])
    }
    fn in_merge(&self) -> bool {
        self.repo.join(".git/MERGE_HEAD").exists()
    }

    fn set_up(&self, remote: &str) -> Result<(), CoreError> {
        if self.repo.join(".git").exists() {
            self.run(&["remote", "set-url", "--", "origin", remote], false)?;
            return Ok(());
        }
        let _ = fs::remove_dir_all(&self.repo);
        fs::create_dir_all(&self.repo)?;
        let r = (|| {
            self.run(&["init", "-q", "-b", BRANCH], false)?;
            self.run(&["remote", "add", "--", "origin", remote], false)?;
            self.run(&["fetch", "-q", "origin"], false)?;
            if self.remote_has_branch() {
                self.run(&["reset", "-q", "--hard", &format!("origin/{BRANCH}")], false)?;
            }
            Ok(())
        })();
        // Неудачный первый fetch не должен оставить .git со своим корнем — повтор начнёт с нуля.
        if r.is_err() {
            let _ = fs::remove_dir_all(&self.repo);
        }
        r
    }

    fn head(&self) -> Option<String> {
        self.stdout(&["rev-parse", "HEAD"]).ok().map(|s| s.trim().to_string()).filter(|s| !s.is_empty())
    }
    fn marker(&self) -> PathBuf {
        self.repo.join(".git").join("relaya-imported")
    }

    /// Разнести репозиторий по локальным файлам, если с последнего удачного импорта HEAD другой:
    /// первый запуск (reset на origin) и упавший прошлый импорт тоже импортируются.
    fn import_if_new(
        &self,
        profile: SyncProfile,
        paths: SyncPaths,
        passphrase: Option<String>,
    ) -> Result<Vec<SyncItem>, CoreError> {
        let Some(head) = self.head() else { return Ok(vec![]) };
        if fs::read_to_string(self.marker()).ok().map(|m| m.trim() == head).unwrap_or(false) {
            return Ok(vec![]);
        }
        let keys_on = profile.effective_items().contains(&SyncItem::Keys);
        let imported =
            sync_import(profile, paths.clone(), passphrase.clone(), self.repo.to_string_lossy().into_owned())?;
        // Ключи без пароля или с неверным паролем пропущены — импорт повторится, когда пароль появится или исправится.
        let keys_pending = keys_on && (passphrase.is_none() || wrong_passphrase_skipped(&paths));
        if !keys_pending {
            let _ = fs::write(self.marker(), &head);
        }
        Ok(imported)
    }

    fn conflicts(&self) -> Result<Vec<SyncConflict>, CoreError> {
        let names = self.stdout(&["diff", "--name-only", "--diff-filter=U"])?;
        Ok(names
            .lines()
            .filter(|l| !l.is_empty())
            .map(|p| SyncConflict {
                path: p.into(),
                mine: self
                    .run(&["show", &format!(":2:{p}")], true)
                    .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
                    .unwrap_or_default(),
                theirs: self
                    .run(&["show", &format!(":3:{p}")], true)
                    .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
                    .unwrap_or_default(),
            })
            .collect())
    }
}

/// Можно ли синхронизироваться с этим адресом (S-GIT-1, S-GIT-2). Разрешены `https://`, `ssh://`,
/// scp-форма `user@host:path`, `file://` и абсолютный путь к локальному репозиторию. Отклоняются транспорты-команды
/// (`ext::`, `fd::` и любые `<имя>::`), всё, что начинается с «-», `http://`, `git://` (без шифрования и проверки сервера) и https-адрес с паролем или токеном.
/// Клиенты вызывают при сохранении профиля; `git_sync` проверяет сам.
#[uniffi::export]
pub fn sync_validate_remote(remote: String) -> Result<(), CoreError> {
    let r = remote.trim();
    let bad = || CoreError::Git(format!("Адрес репозитория не поддерживается: {r}"));
    if r.is_empty() || r.starts_with('-') || r.chars().any(|c| c.is_control()) {
        return Err(bad());
    }
    let lower = r.to_lowercase();
    // `ext::sh -c …`, `fd::…` — git запускает команду; схема с `::` — всегда транспорт-помощник.
    if let Some(i) = lower.find("::") {
        if !lower[..i].contains('/') && !lower[..i].contains(':') {
            return Err(bad());
        }
    }
    if let Some(rest) = lower.strip_prefix("https://") {
        let authority = rest.split('/').next().unwrap_or("");
        if let Some((userinfo, _)) = authority.rsplit_once('@') {
            if userinfo.contains(':') {
                return Err(CoreError::Git(
                    "В адресе репозитория пароль или токен — используйте ssh или credential helper".into(),
                ));
            }
        }
        return if authority.is_empty() { Err(bad()) } else { Ok(()) };
    }
    if let Some(rest) = lower.strip_prefix("ssh://") {
        return if rest.split('/').next().unwrap_or("").is_empty() { Err(bad()) } else { Ok(()) };
    }
    if let Some(rest) = r.strip_prefix("file://") {
        return if rest.starts_with('/') { Ok(()) } else { Err(bad()) };
    }
    if lower.contains("://") {
        return Err(bad());
    }
    // Абсолютный локальный путь: /…, C:\… или C:/…
    let b = r.as_bytes();
    if r.starts_with('/')
        || (b.len() > 2 && b[0].is_ascii_alphabetic() && b[1] == b':' && (b[2] == b'\\' || b[2] == b'/'))
    {
        return Ok(());
    }
    // scp-форма [user@]host:path
    if let Some((host, path)) = r.split_once(':') {
        let host = host.rsplit_once('@').map(|(_, h)| h).unwrap_or(host);
        if !host.is_empty() && !host.contains('/') && !path.is_empty() && !path.starts_with('-') {
            return Ok(());
        }
    }
    Err(bad())
}

/// Один цикл для профиля: выгрузка → коммит → забрать с сервера (слияние) → разнести пришедшее → отправить.
/// Работает синхронно (запускает git) — клиенты вызывают его не из главного потока.
#[uniffi::export]
pub fn git_sync(
    repo: String,
    remote: String,
    machine: String,
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
) -> Result<SyncOutcome, CoreError> {
    let git = Git { repo: PathBuf::from(&repo) };
    sync_validate_remote(remote.clone())?;
    git.set_up(remote.trim())?;
    if git.in_merge() {
        return Ok(SyncOutcome::Conflict { conflicts: git.conflicts()? });
    }
    sync_export(profile.clone(), paths.clone(), passphrase.clone(), repo.clone())?;
    git.run(&["add", "-A"], false)?;
    let dirty = !git.stdout(&["status", "--porcelain"])?.trim().is_empty();
    if dirty {
        git.run(&["commit", "-q", "-m", &format!("Relaya: {machine}")], false)?;
    }
    git.run(&["fetch", "-q", "origin"], false)?;
    let mut pulled = false;
    if git.remote_has_branch() {
        let head = git.stdout(&["rev-parse", "HEAD"]).unwrap_or_default();
        let mut merge = git.run(&["merge", "-q", "--no-edit", &format!("origin/{BRANCH}")], true)?;
        if !merge.status.success() && String::from_utf8_lossy(&merge.stderr).contains("unrelated histories") {
            merge = git
                .run(&["merge", "-q", "--no-edit", "--allow-unrelated-histories", &format!("origin/{BRANCH}")], true)?;
        }
        if !merge.status.success() {
            let mut c = git.conflicts()?;
            let mut resolved = false;
            // deleted.json сливается сам: надгробия двух машин объединяются, конфликт пользователю не нужен.
            if let Some(i) = c.iter().position(|x| x.path == tombstones::FILE) {
                let merged = tombstones::merge_text(&c[i].mine, &c[i].theirs);
                fs::write(Path::new(&repo).join(tombstones::FILE), merged)?;
                git.run(&["add", "--", tombstones::FILE], false)?;
                c.remove(i);
                if c.is_empty() {
                    git.run(&["commit", "-q", "--no-edit"], false)?;
                    resolved = true;
                }
            }
            if !c.is_empty() {
                return Ok(SyncOutcome::Conflict { conflicts: c });
            }
            if !resolved {
                return Err(CoreError::Git(String::from_utf8_lossy(&merge.stderr).trim().to_string()));
            }
        }
        pulled = git.stdout(&["rev-parse", "HEAD"]).unwrap_or_default() != head;
    }
    let imported = git.import_if_new(profile, paths, passphrase)?;
    let ahead = git
        .run(&["rev-list", "--count", &format!("origin/{BRANCH}..HEAD")], true)
        .map(|o| String::from_utf8_lossy(&o.stdout).trim().parse::<i64>().unwrap_or(1))
        .unwrap_or(1);
    let needs_push = !git.remote_has_branch() || ahead > 0;
    if needs_push && git.ok(&["rev-parse", "--verify", "-q", "HEAD"]) {
        git.run(&["push", "-q", "origin", &format!("HEAD:{BRANCH}")], false)?;
    }
    Ok(if dirty || pulled || needs_push || !imported.is_empty() {
        SyncOutcome::Synced { pulled, imported }
    } else {
        SyncOutcome::UpToDate
    })
}

/// Разрешить конфликт (`keep_mine` по пути), закоммитить, разнести и отправить.
#[uniffi::export]
pub fn git_resolve(
    repo: String,
    keep_mine: std::collections::HashMap<String, bool>,
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
) -> Result<Vec<SyncItem>, CoreError> {
    let git = Git { repo: PathBuf::from(&repo) };
    for (path, mine) in &keep_mine {
        git.run(&["checkout", if *mine { "--ours" } else { "--theirs" }, "--", path], false)?;
        git.run(&["add", "--", path], false)?;
    }
    git.run(&["commit", "-q", "--no-edit"], false)?;
    let imported = git.import_if_new(profile, paths, passphrase)?;
    git.run(&["push", "-q", "origin", &format!("HEAD:{BRANCH}")], false)?;
    Ok(imported)
}

/// Отказаться от слияния: ничего не меняется ни здесь, ни на сервере.
#[uniffi::export]
pub fn git_abort_merge(repo: String) {
    let _ = Git { repo: PathBuf::from(repo) }.run(&["merge", "--abort"], true);
}

/// Папка (iCloud Drive): сначала влить пришедшее, потом выгрузить своё.
#[uniffi::export]
pub fn folder_sync(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    folder: String,
) -> Result<Vec<SyncItem>, CoreError> {
    let items = profile.effective_items();
    if profile.needs_export_config(&items) && !profile.tracks_local_config(&items) {
        read_config(&paths.config())?;
    }
    fs::create_dir_all(&folder)?;
    let imported = sync_import(profile.clone(), paths.clone(), passphrase.clone(), folder.clone())?;
    sync_export(profile, paths, passphrase, folder)?;
    Ok(imported)
}

// MARK: - Папка «как в git»

const FOLDER_SSH_CONFIG: &str = "ssh/config";
const FOLDER_SSH_RECOVERY: &str = ".relaya-recovery/base/ssh/config@";

fn folder_ssh_recovery_path(cached: Option<&[u8]>, local: Option<&str>, shared: Option<&str>) -> String {
    use sha2::Digest;
    let mut digest = sha2::Sha256::new();
    for data in [cached, local.map(str::as_bytes), shared.map(str::as_bytes)] {
        digest.update([u8::from(data.is_some())]);
        if let Some(data) = data {
            digest.update((data.len() as u64).to_le_bytes());
            digest.update(data);
        }
    }
    let hex: String = digest.finalize().iter().map(|b| format!("{b:02x}")).collect();
    format!("{FOLDER_SSH_RECOVERY}{hex}")
}

fn reseed_folder_ssh_cache(path: &Path, config: &str) -> Result<(), CoreError> {
    use std::io::Write;
    let tmp = path.with_file_name(format!(".config.{}.relaya-tmp", crate::models::new_id()));
    let mut file = fs::OpenOptions::new().write(true).create_new(true).open(&tmp)?;
    let written = file.write_all(config.as_bytes());
    drop(file);
    let replaced = written.and_then(|()| fs::rename(&tmp, path));
    if replaced.is_err() {
        let _ = fs::remove_file(tmp);
    }
    replaced.map_err(CoreError::from)
}

/// Файлы папки без скрытых файлов и SSH-конфига, который читается отдельно.
fn tree(dir: &Path) -> std::collections::BTreeMap<String, Vec<u8>> {
    fn walk(root: &Path, dir: &Path, out: &mut std::collections::BTreeMap<String, Vec<u8>>) {
        let Ok(entries) = fs::read_dir(dir) else { return };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') {
                continue;
            }
            let p = e.path();
            let Ok(rel) = p.strip_prefix(root) else { continue };
            if rel == Path::new(FOLDER_SSH_CONFIG) {
                continue;
            }
            if p.is_dir() {
                walk(root, &p, out);
                continue;
            }
            if let Ok(data) = fs::read(&p) {
                out.insert(
                    rel.components().map(|c| c.as_os_str().to_string_lossy()).collect::<Vec<_>>().join("/"),
                    data,
                );
            }
        }
    }
    let mut out = Default::default();
    walk(dir, dir, &mut out);
    out
}

/// Записать через временный файл и rename: облачная папка не увидит половину файла.
pub(crate) fn write_atomic(dest: &Path, data: &[u8]) -> Result<(), CoreError> {
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)?;
    }
    let tmp = dest
        .with_file_name(format!(".{}.relaya-tmp", dest.file_name().map(|n| n.to_string_lossy()).unwrap_or_default()));
    fs::write(&tmp, data)?;
    fs::rename(&tmp, dest)?;
    Ok(())
}

fn put_tree(dir: &Path, files: &std::collections::BTreeMap<String, Vec<u8>>) -> Result<(), CoreError> {
    for (rel, data) in files {
        let dest = dir.join(rel);
        if read(&dest).as_deref() != Some(data.as_slice()) {
            write_atomic(&dest, data)?;
        }
    }
    Ok(())
}

/// Папка (iCloud Drive, общая папка) с трёхсторонним слиянием, как в git.
/// База — снимок папки после прошлой удачной синхронизации (в `support/sync/<id профиля>/base`).
/// Своё = база + выгрузка этой машины, чужое = папка сейчас. Изменилась одна сторона — берётся она;
/// обе и по-разному — конфликт в той же форме, что у `git_sync`. Повторный вызов с `keep_mine` по путям
/// разрешает конфликты (true — своё, false — из папки); пока конфликт не разрешён, ничего не пишется.
#[uniffi::export]
pub fn folder_sync_merge(
    profile: SyncProfile,
    paths: SyncPaths,
    passphrase: Option<String>,
    folder: String,
    keep_mine: std::collections::HashMap<String, bool>,
) -> Result<SyncOutcome, CoreError> {
    let folder_p = Path::new(&folder);
    let items = profile.effective_items();
    let local_config = if profile.needs_export_config(&items) { read_config(&paths.config())? } else { None };
    let shared_config =
        if profile.needs_shared_config(&items) { read_config(&folder_p.join(FOLDER_SSH_CONFIG))? } else { None };
    let state = Path::new(&paths.support).join("sync").join(&profile.id);
    let base_dir = state.join("base");
    let new_profile = !state.try_exists()?;
    let history_path = base_dir.join(".ssh-history");
    let tracks_ssh = items.contains(&SyncItem::SshConfig);
    let mut base_config = None;
    let mut first_tracking = new_profile;
    let mut tracked_absence = false;
    if tracks_ssh {
        let cached_path = base_dir.join(FOLDER_SSH_CONFIG);
        base_config = read_config_bytes(&cached_path)?;
        if base_config.is_none() && !new_profile {
            match read_config_bytes(&history_path)?.as_deref() {
                Some(b"never") => first_tracking = true,
                Some(b"absent") => tracked_absence = true,
                _ => {}
            }
        }
        if match &base_config {
            Some(bytes) => std::str::from_utf8(bytes).is_err(),
            None => !first_tracking && !tracked_absence,
        } {
            let path =
                folder_ssh_recovery_path(base_config.as_deref(), local_config.as_deref(), shared_config.as_deref());
            return match keep_mine.get(&path) {
                None => Ok(SyncOutcome::Conflict {
                    conflicts: vec![SyncConflict {
                        path,
                        mine: "Сохранить повреждённую локальную базу и отложить синхронизацию.".into(),
                        theirs: "Заменить только локальную базу SSH-конфигом из общей папки. \
                                 Рабочие конфиги не изменятся; затем запустите синхронизацию снова."
                            .into(),
                    }],
                }),
                Some(true) => Err(CoreError::Io("Локальная база SSH не изменена, синхронизация отложена.".into())),
                Some(false) => {
                    let shared = shared_config.as_deref().ok_or_else(|| {
                        CoreError::Io(
                            "Восстановите SSH-конфиг в общей папке, прежде чем заменять локальную базу.".into(),
                        )
                    })?;
                    fs::create_dir_all(base_dir.join("ssh"))?;
                    reseed_folder_ssh_cache(&cached_path, shared)?;
                    // При выборе восстановления это успех только записи базы, не обмена.
                    Ok(SyncOutcome::Synced { pulled: false, imported: vec![] })
                }
            };
        }
    }
    if keep_mine.keys().any(|path| path.starts_with(FOLDER_SSH_RECOVERY)) {
        return Err(CoreError::Io(
            "Восстановление локальной базы SSH больше не требуется; повторите синхронизацию.".into(),
        ));
    }

    fs::create_dir_all(folder_p)?;
    let mut theirs = tree(folder_p);
    // Первая синхронизация: базой считается папка, своё ложится поверх неё (как reset на origin в git).
    let mut base = if base_dir.exists() { tree(&base_dir) } else { theirs.clone() };
    if tracks_ssh {
        if let Some(shared) = shared_config {
            let shared = shared.into_bytes();
            if first_tracking {
                base_config = Some(shared.clone());
            }
            theirs.insert(FOLDER_SSH_CONFIG.into(), shared);
        }
        if let Some(cached) = base_config {
            base.insert(FOLDER_SSH_CONFIG.into(), cached);
        }
    }

    let stage = state.join("stage");
    let _ = fs::remove_dir_all(&stage);
    fs::create_dir_all(&stage)?;
    put_tree(&stage, &base)?;
    // Надгробия из папки видны выгрузке сразу: свежая правка воскрешает удалённое другой машиной.
    if let Some(t) = theirs.get(tombstones::FILE) {
        let b = base.get(tombstones::FILE).map(|d| String::from_utf8_lossy(d).into_owned()).unwrap_or_default();
        write_atomic(
            &stage.join(tombstones::FILE),
            tombstones::merge_text(&b, &String::from_utf8_lossy(t)).as_bytes(),
        )?;
    }
    sync_export(profile.clone(), paths.clone(), passphrase.clone(), stage.to_string_lossy().into_owned())?;
    let mut mine = tree(&stage);
    if tracks_ssh {
        // Без общего предка-файла пустая выгрузка области не добавляет ssh/config.
        if let Some(staged) = read_config(&stage.join(FOLDER_SSH_CONFIG))?.filter(|s| !tracked_absence || !s.is_empty())
        {
            mine.insert(FOLDER_SSH_CONFIG.into(), staged.into_bytes());
        }
    }
    let _ = fs::remove_dir_all(&stage);

    let mut result = std::collections::BTreeMap::new();
    let mut conflicts = Vec::new();
    let names: std::collections::BTreeSet<&String> = mine.keys().chain(theirs.keys()).collect();
    for name in names {
        let (m, t, b) = (mine.get(name), theirs.get(name), base.get(name));
        let merged_tombs;
        // После удаления оставшийся локальный хост нельзя автоматически вернуть в пока ещё пустую папку.
        let confirm_recreation = tracked_absence && name == FOLDER_SSH_CONFIG && t.is_none() && m.is_some();
        let pick = if m == t || (t == b && !confirm_recreation) {
            m
        } else if m == b {
            t
        } else if name == tombstones::FILE {
            let text = |d: Option<&Vec<u8>>| d.map(|d| String::from_utf8_lossy(d).into_owned()).unwrap_or_default();
            let _ = b;
            merged_tombs = tombstones::merge_text(&text(m), &text(t)).into_bytes();
            Some(&merged_tombs)
        } else {
            match keep_mine.get(name.as_str()) {
                Some(true) => m,
                Some(false) => t,
                None => {
                    let text =
                        |d: Option<&Vec<u8>>| d.map(|d| String::from_utf8_lossy(d).into_owned()).unwrap_or_default();
                    conflicts.push(SyncConflict { path: name.clone(), mine: text(m), theirs: text(t) });
                    continue;
                }
            }
        };
        if let Some(d) = pick {
            result.insert(name.clone(), d.clone());
        }
    }
    if !conflicts.is_empty() {
        return Ok(SyncOutcome::Conflict { conflicts });
    }

    let pushed = result.iter().any(|(k, v)| theirs.get(k) != Some(v));
    if tracks_ssh {
        match fs::remove_file(&history_path) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    }
    put_tree(folder_p, &result)?;
    let imported = sync_import(profile, paths, passphrase, folder.clone())?;
    // Пришло чужое: файл папки не совпал со своим или что-то влилось в локальные файлы (первая синхронизация).
    let pulled = !imported.is_empty() || result.iter().any(|(k, v)| mine.get(k) != Some(v));
    if tracks_ssh {
        match fs::remove_dir_all(&base_dir) {
            Ok(()) => {}
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    } else {
        for stale in base.keys().filter(|name| !result.contains_key(*name)) {
            match fs::remove_file(base_dir.join(stale)) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e.into()),
            }
        }
    }
    put_tree(&base_dir, &result)?;
    if tracks_ssh && !result.contains_key(FOLDER_SSH_CONFIG) {
        write_atomic(&history_path, b"absent")?;
    } else if !tracks_ssh && new_profile {
        write_atomic(&history_path, b"never")?;
    }
    Ok(if pulled || pushed || !imported.is_empty() {
        SyncOutcome::Synced { pulled, imported }
    } else {
        SyncOutcome::UpToDate
    })
}

#[cfg(test)]
mod git_error_tests {
    #[test]
    fn picks_meaningful_line() {
        let t = "Received disconnect from 1.2.3.4 port 22:2: Too many authentication failures\nDisconnected\nfatal: Could not read from remote repository.\n\nPlease make sure you have the correct access rights\nand the repository exists.";
        assert!(crate::ssh_errors::ssh_explain(super::git_error(t)).is_some());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paths(d: &Path) -> SyncPaths {
        SyncPaths { ssh: d.to_string_lossy().into(), support: d.to_string_lossy().into() }
    }
    const CONFIG: &str = "# relaya: group=work\nHost web\n    HostName 10.0.0.1\n\n# relaya: group=home\nHost nas\n    HostName 192.168.1.5\n\nHost github.com\n    User git\n";

    #[test]
    fn vault_roundtrip() {
        fn requires_zeroize_on_drop<T: zeroize::ZeroizeOnDrop>() {}
        requires_zeroize_on_drop::<ChaCha20Poly1305>();
        let blob = key_encrypt(b"PRIVATE".to_vec(), "pw".into(), MIN_ROUNDS);
        let fresh = key_encrypt(b"PRIVATE".to_vec(), "pw".into(), MIN_ROUNDS);
        assert_ne!(&blob[5..21], &fresh[5..21]);
        assert_ne!(&blob[25..37], &fresh[25..37]);
        let mut tampered = blob.clone();
        *tampered.last_mut().unwrap() ^= 1;
        assert_eq!(key_decrypt(tampered, "pw".into()), Err(CoreError::Decrypt));
        assert_eq!(key_decrypt(blob[..37].to_vec(), "pw".into()), Err(CoreError::Decrypt));
        assert_eq!(key_decrypt(blob.clone(), "pw".into()).unwrap(), b"PRIVATE");
        assert_eq!(key_decrypt(blob.clone(), "nope".into()), Err(CoreError::Decrypt));
        // Итерации вне границ отвергаются сразу, без расчёта ключа.
        for rounds in [1u32, MIN_ROUNDS - 1, MAX_ROUNDS + 1, u32::MAX] {
            let mut bad = blob.clone();
            bad[21..25].copy_from_slice(&rounds.to_be_bytes());
            assert_eq!(key_decrypt(bad, "pw".into()), Err(CoreError::Decrypt));
        }
    }

    #[test]
    fn decrypts_v0184_rlyk1() {
        let blob = include_bytes!("../tests/fixtures/v0184.rlyk");
        assert_eq!(key_decrypt(blob.to_vec(), "fixture-only".into()).unwrap(), b"Relaya synthetic migration fixture");
    }

    #[test]
    fn extract_merge() {
        let work = config_extract(CONFIG.into(), vec!["web".into()]);
        assert!(work.contains("Host web") && work.contains("# relaya: group=work") && !work.contains("nas"));
        let merged = config_merge("Host nas\n    HostName old\n\nHost web\n    HostName 1.1.1.1\n".into(), work);
        assert!(merged.contains("10.0.0.1") && !merged.contains("1.1.1.1") && merged.contains("HostName old"));
    }

    #[test]
    fn shared_blocks_split_on_export_and_import() {
        let shared = "# relaya: group=work\nHost a b\n    User x\n\nHost c\n    User y\n";
        assert_eq!(
            config_extract(shared.into(), vec!["a".into(), "c".into()]),
            "# relaya: group=work\nHost a\n    User x\n\nHost c\n    User y\n"
        );
        assert_eq!(
            config_extract(shared.into(), vec!["a".into(), "b".into()]),
            "# relaya: group=work\nHost a b\n    User x\n"
        );
        // Пришёл `Host a` — локальный `b` остаётся со своими настройками.
        assert_eq!(
            config_merge(shared.into(), "Host a\n    User new\n".into()),
            "# relaya: group=work\nHost b\n    User x\n\nHost a\n    User new\n\nHost c\n    User y\n"
        );
        // Пришёл общий `Host a b` — заменяет и общий, и отдельные локальные блоки, без дублей.
        assert_eq!(
            config_merge(shared.into(), "Host a b\n    User z\n".into()),
            "Host a b\n    User z\n\nHost c\n    User y\n"
        );
        assert_eq!(
            config_merge(
                "Host a\n    User 1\n\nHost m\n    User m\n\nHost b\n    User 2\n".into(),
                "Host a b\n    User z\n".into()
            ),
            "Host a b\n    User z\n\nHost m\n    User m\n"
        );
    }

    #[test]
    fn regression_layered_alias_import_is_read_only() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        let layered = "# relaya: group=homelab-local\nHost lab-box\n    HostName 192.0.2.10\n    User admin\n\nHost lab-box 192.0.2.10\n    KexAlgorithms ^mlkem768x25519-sha256\n";
        fs::create_dir(remote.path().join("ssh")).unwrap();
        fs::write(remote.path().join("ssh/config"), layered).unwrap();
        fs::write(local.path().join("config"), CONFIG).unwrap();
        let result =
            sync_import(sync_new_profile("all".into()), paths(local.path()), None, remote.path().display().to_string());
        assert_eq!(fs::read_to_string(local.path().join("config")).unwrap(), CONFIG);
        assert!(result.is_err());
        assert!(!local.path().join("config.bak").exists());
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn darwin_directory_lock_interoperates_in_both_process_orders() {
        use std::io::{BufRead, BufReader};
        use std::process::{Command, Stdio};
        let tmp = tempfile::tempdir().unwrap();
        let script = "import os,sys\ntry: fd=os.open(sys.argv[1], os.O_RDONLY|os.O_DIRECTORY|os.O_EXLOCK|os.O_NONBLOCK|os.O_CLOEXEC)\nexcept BlockingIOError: sys.exit(42)\nprint('locked', flush=True)\nsys.stdin.read()";
        let child = || {
            let mut cmd = Command::new("/usr/bin/python3");
            cmd.args(["-c", script]).arg(tmp.path()).stdin(Stdio::piped()).stdout(Stdio::piped());
            cmd
        };
        let guard = lock_config(&paths(tmp.path())).unwrap();
        assert_eq!(child().output().unwrap().status.code(), Some(42));
        drop(guard);
        let mut other = child().spawn().unwrap();
        let mut line = String::new();
        BufReader::new(other.stdout.take().unwrap()).read_line(&mut line).unwrap();
        assert_eq!(line, "locked\n");
        let dir = fs::File::open(tmp.path()).unwrap();
        assert!(matches!(dir.try_lock(), Err(std::fs::TryLockError::WouldBlock)));
        drop(other.stdin.take());
        assert!(other.wait().unwrap().success());
        dir.try_lock().unwrap();
    }

    #[test]
    fn scoped_ip_export_rejects_duplicate_sibling_after_match() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        let text = "Host lab-box\n    User admin\nMatch originalhost other\n    User other\nHost lab-box 192.0.2.10\n    Port 2222\n";
        fs::write(local.path().join("config"), text).unwrap();
        let mut profile = sync_new_profile("ip".into());
        profile.scope = SyncScope { all_hosts: false, groups: vec![], hosts: vec!["192.0.2.10".into()] };
        assert!(sync_export(profile, paths(local.path()), None, remote.path().display().to_string()).is_err());
        assert_eq!(fs::read_dir(remote.path()).unwrap().count(), 0);
    }

    #[test]
    fn quoted_shared_alias_refuses_affected_writes_only() {
        let local = tempfile::tempdir().unwrap();
        let repo = tempfile::tempdir().unwrap();
        let text =
            "Host box\n    User first\nHost \"box\" '192.0.2.10'\n    Port 2202\nHost other\n    User preserve\n";
        fs::write(local.path().join("config"), text).unwrap();
        fs::write(local.path().join("config.bak"), "prior backup").unwrap();
        fs::create_dir(repo.path().join("ssh")).unwrap();
        fs::write(repo.path().join("ssh/config"), "Host 192.0.2.10\n    User changed\n").unwrap();
        let profile = sync_new_profile("all".into());
        assert!(sync_import(profile.clone(), paths(local.path()), None, repo.path().display().to_string()).is_err());
        assert_eq!(fs::read_to_string(local.path().join("config")).unwrap(), text);
        assert_eq!(fs::read_to_string(local.path().join("config.bak")).unwrap(), "prior backup");
        let mut doc = Document::new(text);
        let mut host = parse_config(text.to_owned()).remove(0);
        host.user = Some("new".into());
        assert!(doc.upsert(&host, Some("box")).is_err());
        assert!(doc.remove("box").is_err());
        assert!(crate::ssh_config::config_set_meta(
            text.into(),
            "192.0.2.10".into(),
            Some("change".into()),
            vec![],
            None,
            None,
            false
        )
        .is_err());
        assert_eq!(doc.text(), text);
        assert!(checked_merge(text, "Host other\n    User changed\n".into())
            .unwrap()
            .starts_with("Host box\n    User first\nHost \"box\" '192.0.2.10'\n    Port 2202\n"));
        let simple =
            checked_merge("Host \"box\" 'second'\n    User original\n", "Host box\n    User new\n".into()).unwrap();
        assert!(simple.contains("Host second\n    User original\n") && simple.contains("Host box\n    User new\n"));
    }

    #[test]
    fn out_of_scope_host_tombstone_does_not_block_import() {
        let local = tempfile::tempdir().unwrap();
        let repo = tempfile::tempdir().unwrap();
        let text = "# relaya: group=work\nHost web\n    User original\nHost lab-box\n    User first\nHost \"lab-box\" peer\n    Port 2202\n";
        fs::write(local.path().join("config"), text).unwrap();
        fs::create_dir(repo.path().join("ssh")).unwrap();
        fs::create_dir(repo.path().join("relaya")).unwrap();
        fs::write(repo.path().join("ssh/config"), "# relaya: group=work\nHost web\n    User changed\n").unwrap();
        fs::write(
            repo.path().join(tombstones::FILE),
            r#"[{"kind":"host","key":"lab-box","machine":"fixture","deletedAt":"2026-12-01T00:00:00.000Z"}]"#,
        )
        .unwrap();
        let mut p = sync_new_profile("all".into());
        assert!(sync_import(p.clone(), paths(local.path()), None, repo.path().display().to_string()).is_err());
        assert_eq!(fs::read_to_string(local.path().join("config")).unwrap(), text);
        p.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        sync_import(p.clone(), paths(local.path()), None, repo.path().display().to_string()).unwrap();
        let after = fs::read_to_string(local.path().join("config")).unwrap();
        assert!(
            after.contains("User changed")
                && after.ends_with("Host lab-box\n    User first\nHost \"lab-box\" peer\n    Port 2202\n")
        );
        assert_eq!(fs::read_to_string(local.path().join("config.bak")).unwrap(), text);
        fs::write(repo.path().join("ssh/config"), &after).unwrap();
        sync_export(p, paths(local.path()), None, repo.path().display().to_string()).unwrap();
        let shared = fs::read_to_string(repo.path().join("ssh/config")).unwrap();
        assert!(shared.ends_with("Host lab-box\n    User first\nHost \"lab-box\" peer\n    Port 2202\n"));
    }

    #[test]
    fn unreadable_config_is_not_an_empty_merge_source() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        fs::create_dir(remote.path().join("ssh")).unwrap();
        fs::write(remote.path().join("ssh/config"), CONFIG).unwrap();
        fs::write(local.path().join("config"), [0xff]).unwrap();
        let p = sync_new_profile("all".into());
        assert!(sync_import(p.clone(), paths(local.path()), None, remote.path().display().to_string()).is_err());
        assert!(sync_export(p, paths(local.path()), None, remote.path().display().to_string()).is_err());
        assert_eq!(fs::read(local.path().join("config")).unwrap(), [0xff]);
        assert_eq!(fs::read_to_string(remote.path().join("ssh/config")).unwrap(), CONFIG);
        assert!(!local.path().join("config.bak").exists());
    }

    #[test]
    fn snippets_exchange_and_tombstones_ignore_opaque_ssh_config() {
        let (a, shared, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let mut profile = sync_new_profile("snippets".into());
        profile.items = vec![SyncItem::Snippets];
        let snippets: Vec<Snippet> = ["keep", "remove"]
            .into_iter()
            .map(|id| Snippet { id: id.into(), name: id.into(), command: "true".into(), tags: vec![] })
            .collect();
        let a_config = a.path().join("config");
        let b_config = b.path().join("config");
        let shared_config = shared.path().join("ssh/config");
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        for path in [&a_config, &b_config, &shared_config] {
            fs::write(path, [0xff]).unwrap();
        }
        fs::create_dir(shared.path().join("relaya")).unwrap();
        let deleted_at =
            (chrono::Utc::now() + chrono::Duration::minutes(1)).format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        let tombs = shared.path().join(tombstones::FILE);
        let host_tomb = Tombstone {
            kind: "host".into(),
            key: "web".into(),
            deleted_at: deleted_at.clone(),
            machine: "fixture".into(),
            revived_at: None,
            raw_deleted_at: deleted_at,
        };
        fs::write(&tombs, encode_sorted(&[&host_tomb])).unwrap();
        fs::write(a.path().join("snippets.json"), encode_sorted(&snippets)).unwrap();
        assert!(sync_export(profile.clone(), paths(a.path()), None, dir.clone())
            .unwrap()
            .contains(&"relaya/snippets.json".into()));
        assert_eq!(sync_import(profile.clone(), paths(b.path()), None, dir.clone()).unwrap(), [SyncItem::Snippets]);
        assert_eq!(fs::read(b.path().join("snippets.json")).unwrap(), encode_sorted(&snippets).as_bytes());
        let snippet_tomb = Tombstone { kind: "snippet".into(), key: "remove".into(), ..host_tomb.clone() };
        fs::write(&tombs, encode_sorted(&[host_tomb, snippet_tomb])).unwrap();
        assert_eq!(sync_import(profile.clone(), paths(b.path()), None, dir.clone()).unwrap(), [SyncItem::Snippets]);
        assert_eq!(fs::read(b.path().join("snippets.json")).unwrap(), encode_sorted(&[&snippets[0]]).as_bytes());
        folder_sync(profile.clone(), paths(b.path()), None, dir.clone()).unwrap();
        folder_sync_merge(profile, paths(b.path()), None, dir, Default::default()).unwrap();
        for path in [&a_config, &b_config, &shared_config] {
            assert_eq!(fs::read(path).unwrap(), [0xff]);
            assert!(!path.with_extension("bak").exists());
        }
    }

    #[test]
    fn invalid_config_required_for_import_snapshot_fails_before_snippets() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut profile = sync_new_profile("hosts and snippets".into());
        profile.items = vec![SyncItem::SshConfig, SyncItem::Snippets];
        fs::write(local.path().join("config"), [0xff]).unwrap();
        fs::write(local.path().join("config.bak"), b"previous").unwrap();
        fs::create_dir(shared.path().join("relaya")).unwrap();
        fs::write(
            shared.path().join("relaya/snippets.json"),
            br#"[{"id":"new","name":"new","command":"true","tags":[]}]"#,
        )
        .unwrap();
        assert!(matches!(
            sync_import(profile, paths(local.path()), None, shared.path().display().to_string()),
            Err(CoreError::Io(_))
        ));
        assert!(!local.path().join("snippets.json").exists());
        assert!(!local.path().join("sync").exists());
        assert_eq!(fs::read(local.path().join("config")).unwrap(), [0xff]);
        assert_eq!(fs::read(local.path().join("config.bak")).unwrap(), b"previous");
    }

    #[test]
    fn invalid_shared_config_required_for_hosts_fails_before_writes() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let profile = sync_new_profile("hosts and snippets".into());
        let local_config = local.path().join("config");
        let shared_config = shared.path().join("ssh/config");
        let local_snippets = local.path().join("snippets.json");
        let shared_snippets = shared.path().join("relaya/snippets.json");
        let new_snippet = br#"[{"id":"new","name":"new","command":"true","tags":[]}]"#;
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        fs::create_dir(shared_snippets.parent().unwrap()).unwrap();
        fs::write(&local_config, CONFIG).unwrap();
        fs::write(&shared_config, [0xff]).unwrap();
        fs::write(&shared_snippets, new_snippet).unwrap();
        assert!(matches!(sync_import(profile.clone(), paths(local.path()), None, dir.clone()), Err(CoreError::Io(_))));
        assert!(!local_snippets.exists());
        fs::write(&local_snippets, b"[]").unwrap();
        assert!(matches!(sync_export(profile.clone(), paths(local.path()), None, dir.clone()), Err(CoreError::Io(_))));
        assert!(matches!(
            folder_sync_merge(profile, paths(local.path()), None, dir, Default::default()),
            Err(CoreError::Io(_))
        ));
        assert_eq!(fs::read(&local_config).unwrap(), CONFIG.as_bytes());
        assert_eq!(fs::read(&shared_config).unwrap(), [0xff]);
        assert_eq!(fs::read(&shared_snippets).unwrap(), new_snippet);
        assert!(!local_config.with_extension("bak").exists());
        assert!(!local.path().join("sync").exists());
    }

    #[test]
    fn folder_snippets_only_does_not_seed_ssh_before_same_profile_enables_hosts() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let mut profile = sync_new_profile("same profile".into());
        profile.items = vec![SyncItem::Snippets];
        let base_config = local.path().join("sync").join(&profile.id).join("base/ssh/config");
        let shared_config = shared.path().join("ssh/config");
        let local_config = local.path().join("config");
        let snippet =
            encode_sorted(&[Snippet { id: "new".into(), name: "new".into(), command: "true".into(), tags: vec![] }]);
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        fs::write(&shared_config, [0xff]).unwrap();
        fs::write(local.path().join("snippets.json"), &snippet).unwrap();
        assert!(matches!(
            folder_sync_merge(profile.clone(), paths(local.path()), None, dir.clone(), Default::default()).unwrap(),
            SyncOutcome::Synced { .. }
        ));
        assert_eq!(fs::read(shared.path().join("relaya/snippets.json")).unwrap(), snippet.as_bytes());
        assert_eq!(fs::read(&shared_config).unwrap(), [0xff]);
        assert!(!base_config.exists());
        assert!(!local_config.exists());

        fs::write(&shared_config, CONFIG).unwrap();
        profile.items.push(SyncItem::SshConfig);
        assert!(matches!(
            folder_sync_merge(profile, paths(local.path()), None, dir, Default::default()).unwrap(),
            SyncOutcome::Synced { imported, .. } if imported.contains(&SyncItem::SshConfig)
        ));
        assert!(fs::read_to_string(local_config).unwrap().contains("Host web"));
        assert_eq!(fs::read(base_config).unwrap(), fs::read(shared_config).unwrap());
    }

    #[test]
    fn folder_snippets_only_preserves_tracked_baseline_when_shared_ssh_is_deleted() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let mut profile = sync_new_profile("tracked then snippets".into());
        profile.items = vec![SyncItem::SshConfig, SyncItem::Snippets];
        let base_config = local.path().join("sync").join(&profile.id).join("base/ssh/config");
        let shared_config = shared.path().join("ssh/config");
        let local_config = local.path().join("config");
        fs::write(&local_config, "Host web\n    HostName tracked\n").unwrap();
        folder_sync_merge(profile.clone(), paths(local.path()), None, dir.clone(), Default::default()).unwrap();
        let baseline = fs::read(&base_config).unwrap();

        profile.items = vec![SyncItem::Snippets];
        fs::write(&shared_config, [0xff]).unwrap();
        folder_sync_merge(profile.clone(), paths(local.path()), None, dir.clone(), Default::default()).unwrap();
        assert_eq!(fs::read(&shared_config).unwrap(), [0xff]);
        assert_eq!(fs::read(&base_config).unwrap(), baseline);
        fs::remove_file(&shared_config).unwrap();
        folder_sync_merge(profile.clone(), paths(local.path()), None, dir.clone(), Default::default()).unwrap();
        assert!(!shared_config.exists());
        assert_eq!(fs::read(&base_config).unwrap(), baseline);

        profile.items.push(SyncItem::SshConfig);
        folder_sync_merge(profile, paths(local.path()), None, dir, Default::default()).unwrap();
        assert!(!shared_config.exists());
        assert!(!base_config.exists());
    }

    #[test]
    fn folder_empty_scope_after_ssh_deletion_keeps_syncing_desktops() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut p = sync_new_profile("work".into());
        p.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        p.items = vec![SyncItem::SshConfig, SyncItem::Desktops];
        let merge = || {
            folder_sync_merge(
                p.clone(),
                paths(local.path()),
                None,
                shared.path().display().to_string(),
                Default::default(),
            )
            .unwrap()
        };
        let base = local.path().join("sync").join(&p.id).join("base");
        let remote = shared.path().join("ssh/config");
        let config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let outside = "# relaya: group=home\r\nHost outside\r\n    User untouched";
        fs::write(&config, outside).unwrap();
        fs::write(&backup, b"previous backup").unwrap();

        assert!(matches!(merge(), SyncOutcome::Synced { .. }));
        assert_eq!(fs::read(&remote).unwrap(), b"");
        assert_eq!(fs::read(base.join("ssh/config")).unwrap(), b"");
        fs::remove_file(&remote).unwrap();
        assert!(!matches!(merge(), SyncOutcome::Conflict { .. }));
        assert_eq!(fs::read(base.join(".ssh-history")).unwrap(), b"absent");

        for name in ["first edit", "second edit"] {
            let desktop = serde_json::json!([{"id":"desk","name":name,"kind":"vnc","address":"127.0.0.1",
                "port":5900,"user":"test","fullScreen":false,"group":"work"}]);
            fs::write(local.path().join("desktops.json"), desktop.to_string()).unwrap();
            let outcome = merge();
            assert!(matches!(outcome, SyncOutcome::Synced { .. }), "{outcome:?}");
            let published = fs::read(shared.path().join("relaya/desktops.json")).unwrap();
            assert_eq!(serde_json::from_slice::<serde_json::Value>(&published).unwrap(), desktop);
            assert_eq!(merge(), SyncOutcome::UpToDate);
            assert!(!remote.exists() && !base.join("ssh/config").exists());
            assert_eq!(fs::read(base.join(".ssh-history")).unwrap(), b"absent");
            assert_eq!(fs::read(&config).unwrap(), outside.as_bytes());
            assert_eq!(fs::read(&backup).unwrap(), b"previous backup");
        }

        fs::write(&remote, b"").unwrap();
        assert!(!matches!(merge(), SyncOutcome::Conflict { .. }));
        assert_eq!(fs::read(&remote).unwrap(), b"");
        assert_eq!(fs::read(base.join("ssh/config")).unwrap(), b"");
        assert!(!base.join(".ssh-history").exists());
    }

    #[test]
    fn folder_recreated_shared_host_conflicts_after_tracked_deletion() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut p = sync_new_profile("recreated".into());
        p.items = vec![SyncItem::SshConfig];
        let merge = || {
            folder_sync_merge(
                p.clone(),
                paths(local.path()),
                None,
                shared.path().display().to_string(),
                Default::default(),
            )
            .unwrap()
        };
        let config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let cached = local.path().join("sync").join(&p.id).join("base/ssh/config");
        let remote = shared.path().join("ssh/config");
        let retained = "Host web\n    HostName retained\n";
        let recovered = "Host web\n    HostName recovered\n";
        fs::write(&config, retained).unwrap();
        merge();
        assert_eq!(fs::read(&remote).unwrap(), fs::read(&cached).unwrap());
        fs::write(&backup, b"previous backup").unwrap();
        fs::remove_file(&remote).unwrap();
        merge();
        assert!(!cached.exists() && !remote.exists());
        assert!(matches!(merge(), SyncOutcome::Conflict { .. }));
        assert!(!remote.exists());
        fs::write(&remote, recovered).unwrap();
        let outcome = merge();
        assert_eq!(fs::read_to_string(&remote).unwrap(), recovered);
        assert_eq!(fs::read_to_string(&config).unwrap(), retained);
        assert_eq!(fs::read(&backup).unwrap(), b"previous backup");
        assert!(!cached.exists());
        assert!(matches!(outcome, SyncOutcome::Conflict { conflicts } if conflicts.len() == 1
            && conflicts[0].path == "ssh/config" && conflicts[0].mine.contains("HostName retained")
            && conflicts[0].theirs.contains("HostName recovered")));
    }

    #[test]
    fn folder_missing_established_base_requires_explicit_cache_only_reseed() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut p = sync_new_profile("lost base".into());
        p.items = vec![SyncItem::SshConfig];
        let dir = shared.path().display().to_string();
        let merge =
            |p: &SyncProfile, choices| folder_sync_merge(p.clone(), paths(local.path()), None, dir.clone(), choices);
        let config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let remote = shared.path().join("ssh/config");
        let state = local.path().join("sync").join(&p.id);
        let base = state.join("base");
        let retained = "Host box\n    User retained\n";
        let recovered = "Host box\n    User recovered\n";
        fs::write(&config, retained).unwrap();
        merge(&p, Default::default()).unwrap();
        fs::remove_dir_all(&base).unwrap();
        p.items = vec![SyncItem::Snippets];
        merge(&p, Default::default()).unwrap();
        p.items = vec![SyncItem::SshConfig];
        fs::write(&remote, recovered).unwrap();
        fs::write(&backup, b"existing").unwrap();
        let live_unchanged = || {
            assert_eq!(fs::read_to_string(&config).unwrap(), retained);
            assert_eq!(fs::read_to_string(&remote).unwrap(), recovered);
            assert_eq!(fs::read(&backup).unwrap(), b"existing");
        };
        let SyncOutcome::Conflict { conflicts } = merge(&p, Default::default()).unwrap() else {
            panic!("expected recovery")
        };
        let path = &conflicts[0].path;
        assert!(path.starts_with(FOLDER_SSH_RECOVERY));
        assert!(matches!(merge(&p, [(path.clone(), true)].into()), Err(CoreError::Io(_))));
        for choice in ["ssh/config", ".relaya-recovery/base/ssh/config@stale"] {
            assert!(matches!(merge(&p, [(choice.to_owned(), false)].into()), Ok(SyncOutcome::Conflict { .. })));
        }
        live_unchanged();
        assert!(!base.join("ssh").exists());
        assert!(!state.join("stage").exists());
        assert_eq!(
            merge(&p, [(path.clone(), false)].into()).unwrap(),
            SyncOutcome::Synced { pulled: false, imported: vec![] }
        );
        live_unchanged();
        assert_eq!(fs::read_to_string(base.join("ssh/config")).unwrap(), recovered);
    }

    #[test]
    fn folder_legacy_ssh_cache_recovery_only_reseeds_the_baseline() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let mut profile = sync_new_profile("work".into());
        profile.items = vec![SyncItem::SshConfig];
        profile.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        let state = local.path().join("sync").join(&profile.id);
        let base_config = state.join("base/ssh/config");
        let shared_config = shared.path().join("ssh/config");
        let local_config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let snapshot = state.join("base/relaya/untouched");
        let inside = "# relaya: group=work\nHost web\n    User work\n";
        let outside_local = "# relaya: group=home\nHost local-only\n    User local\n";
        let outside_shared = "# relaya: group=other\nHost shared-only\n    User shared\n";
        let live_local = format!("{inside}\n{outside_local}");
        let live_shared = format!("{inside}\n{outside_shared}");
        fs::create_dir_all(base_config.parent().unwrap()).unwrap();
        fs::create_dir(snapshot.parent().unwrap()).unwrap();
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        fs::write(&base_config, [0xff]).unwrap();
        fs::write(&local_config, &live_local).unwrap();
        fs::write(&shared_config, &live_shared).unwrap();
        fs::write(&backup, b"prior backup").unwrap();
        fs::write(&snapshot, b"prior state").unwrap();

        let merge = |choice: Option<(&str, bool)>| {
            let choices = choice.map(|(path, mine)| (path.to_owned(), mine)).into_iter().collect();
            folder_sync_merge(profile.clone(), paths(local.path()), None, dir.clone(), choices)
        };
        let unchanged = |expected_shared: &[u8]| {
            assert_eq!(fs::read(&local_config).unwrap(), live_local.as_bytes());
            assert_eq!(fs::read(&shared_config).unwrap(), expected_shared);
            assert_eq!(fs::read(&backup).unwrap(), b"prior backup");
            assert_eq!(fs::read(&snapshot).unwrap(), b"prior state");
            assert_eq!(fs::read_dir(base_config.parent().unwrap()).unwrap().count(), 1);
            assert!(!state.join("stage").exists());
        };
        let SyncOutcome::Conflict { conflicts } = merge(Some(("ssh/config", false))).unwrap() else {
            panic!("expected cache recovery, not an ordinary SSH conflict")
        };
        assert_eq!(conflicts.len(), 1);
        let recovery_path = &conflicts[0].path;
        assert!(recovery_path.starts_with(".relaya-recovery/base/ssh/config@"));
        assert!(conflicts[0].mine.contains("отложить"));
        assert!(conflicts[0].theirs.contains("локальную базу"));
        unchanged(live_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);

        assert!(matches!(
            merge(Some((recovery_path, true))),
            Err(CoreError::Io(message)) if message.contains("отложена")
        ));
        unchanged(live_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);
        fs::write(&shared_config, [0xfe]).unwrap();
        assert!(matches!(merge(Some((recovery_path, false))), Err(CoreError::Io(_))));
        unchanged(&[0xfe]);
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);

        let changed_shared = live_shared.replace("User work", "User newer");
        fs::write(&shared_config, &changed_shared).unwrap();
        let SyncOutcome::Conflict { conflicts } = merge(Some((recovery_path, false))).unwrap() else {
            panic!("a changed shared config must need a new recovery choice")
        };
        assert_ne!(&conflicts[0].path, recovery_path);
        unchanged(changed_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);
        fs::remove_file(&shared_config).unwrap();
        let SyncOutcome::Conflict { conflicts } = merge(Some((recovery_path, false))).unwrap() else {
            panic!("a removed shared config must need a new recovery choice")
        };
        assert!(matches!(merge(Some((&conflicts[0].path, false))), Err(CoreError::Io(_))));
        assert!(!shared_config.exists());
        assert_eq!(fs::read(&local_config).unwrap(), live_local.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);
        fs::write(&shared_config, &live_shared).unwrap();

        fs::write(&local_config, outside_local).unwrap();
        let SyncOutcome::Conflict { conflicts } = merge(Some((recovery_path, false))).unwrap() else {
            panic!("a changed local config must need a new recovery choice")
        };
        assert_ne!(&conflicts[0].path, recovery_path);
        assert_eq!(fs::read(&local_config).unwrap(), outside_local.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xff]);
        fs::write(&local_config, &live_local).unwrap();

        fs::write(&base_config, [0xfe]).unwrap();
        let SyncOutcome::Conflict { conflicts } = merge(Some((recovery_path, false))).unwrap() else {
            panic!("a changed cached config must need a new recovery choice")
        };
        assert_ne!(&conflicts[0].path, recovery_path);
        unchanged(live_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), [0xfe]);
        fs::write(&base_config, [0xff]).unwrap();

        assert_eq!(
            merge(Some((recovery_path, false))).unwrap(),
            SyncOutcome::Synced { pulled: false, imported: vec![] }
        );
        unchanged(live_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), live_shared.as_bytes());

        let changed_local = live_local.replace("User work", "User edited");
        fs::write(&local_config, &changed_local).unwrap();
        assert!(matches!(merge(Some((recovery_path, false))), Err(CoreError::Io(_))));
        assert_eq!(fs::read(&local_config).unwrap(), changed_local.as_bytes());
        assert_eq!(fs::read(&shared_config).unwrap(), live_shared.as_bytes());
        assert_eq!(fs::read(&base_config).unwrap(), live_shared.as_bytes());
        assert!(matches!(merge(None).unwrap(), SyncOutcome::Synced { .. }));
        assert_eq!(fs::read(&local_config).unwrap(), changed_local.as_bytes());
        let exchanged = fs::read_to_string(&shared_config).unwrap();
        assert!(exchanged.contains("User edited"));
        assert!(exchanged.contains(outside_shared));
        assert!(!exchanged.contains("local-only"));
    }

    #[test]
    fn folder_ssh_cache_read_failure_is_not_recoverable_utf8_conflict() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let profile = sync_new_profile("unreadable cache".into());
        let state = local.path().join("sync").join(&profile.id);
        let base_config = state.join("base").join("ssh/config");
        let sentinel = base_config.join("sentinel");
        fs::create_dir_all(&base_config).unwrap();
        fs::write(&sentinel, b"preserve").unwrap();
        let choices = [(".relaya-recovery/base/ssh/config@stale".to_owned(), false)].into();
        assert!(matches!(
            folder_sync_merge(profile, paths(local.path()), None, shared.path().display().to_string(), choices),
            Err(CoreError::Io(message)) if message.starts_with(&format!("{}: ", base_config.display()))
        ));
        assert_eq!(fs::read(sentinel).unwrap(), b"preserve");
        assert!(!state.join("stage").exists());
        assert!(!shared.path().join("ssh").exists());
        assert!(!local.path().join("config").exists());
    }

    #[test]
    fn key_import_needs_shared_config_only_for_scoped_profiles() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        fs::create_dir(shared.path().join("ssh")).unwrap();
        fs::create_dir(shared.path().join("keys")).unwrap();
        fs::write(local.path().join("config"), [0xff]).unwrap();
        fs::write(shared.path().join("ssh/config"), [0xfe]).unwrap();
        fs::write(
            shared.path().join("keys/id_test.relaya-key"),
            key_encrypt(b"test key".to_vec(), "pw".into(), MIN_ROUNDS),
        )
        .unwrap();
        let mut profile = sync_new_profile("keys".into());
        profile.items = vec![SyncItem::Keys];
        let pass = Some("pw".into());
        let mut scoped = profile.clone();
        scoped.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        assert!(matches!(sync_import(scoped, paths(local.path()), pass.clone(), dir.clone()), Err(CoreError::Io(_))));
        assert!(!local.path().join("id_test").exists());
        assert!(!local.path().join("sync").exists());
        assert!(matches!(
            sync_export(profile.clone(), paths(local.path()), pass.clone(), dir.clone()),
            Err(CoreError::Io(_))
        ));
        assert!(!local.path().join("sync").exists());
        assert_eq!(sync_import(profile, paths(local.path()), pass, dir).unwrap(), [SyncItem::Keys]);
        assert_eq!(fs::read(local.path().join("id_test")).unwrap(), b"test key");
        assert_eq!(fs::read(local.path().join("config")).unwrap(), [0xff]);
        assert_eq!(fs::read(shared.path().join("ssh/config")).unwrap(), [0xfe]);
        assert!(!local.path().join("config.bak").exists());
    }

    #[test]
    fn scoped_import_skips_alias_with_only_outside_occurrences_before_validation() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let dir = shared.path().display().to_string();
        let local_config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let shared_config = shared.path().join("ssh/config");
        let safe = "# relaya: group=work\nHost safe\n    User old\n";
        let outside = "# relaya: group=home\nHost moving\n    User home\n\nHost \"MOVING\" peer\n    UseKeychain yes\n";
        let original = format!("{safe}\n{outside}");
        let incoming = "# relaya: group=work\nHost moving\n    User remote\n";
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        fs::write(&local_config, &original).unwrap();
        fs::write(&backup, b"prior backup").unwrap();
        fs::write(&shared_config, incoming).unwrap();
        let mut profile = sync_new_profile("work".into());
        profile.items = vec![SyncItem::SshConfig];
        profile.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        assert!(sync_import(profile.clone(), paths(local.path()), None, dir.clone()).unwrap().is_empty());
        assert_eq!(fs::read(&local_config).unwrap(), original.as_bytes());
        assert_eq!(fs::read(&backup).unwrap(), b"prior backup");

        let safe = safe.replace("User old", "User new");
        fs::write(&shared_config, format!("{incoming}\n{safe}")).unwrap();
        assert_eq!(sync_import(profile, paths(local.path()), None, dir).unwrap(), [SyncItem::SshConfig]);
        let expected = crate::ssh_config::config_for_platform(
            format!("{safe}\n{outside}"),
            crate::ssh_config::ConfigPlatform::current(),
        );
        assert_eq!(fs::read(&local_config).unwrap(), expected.as_bytes());
        assert_eq!(fs::read(&backup).unwrap(), original.as_bytes());
    }

    #[test]
    fn scoped_import_refuses_alias_with_mixed_occurrences_before_writes() {
        let (local, shared) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let local_config = local.path().join("config");
        let backup = local.path().join("config.bak");
        let shared_config = shared.path().join("ssh/config");
        let original =
            b"# relaya: group=work\r\nHost moving\r\n    User work\r\n\r\nHost \"MOVING\" peer\r\n    User home";
        fs::create_dir(shared_config.parent().unwrap()).unwrap();
        fs::write(&local_config, original).unwrap();
        fs::write(&backup, b"prior backup").unwrap();
        fs::write(&shared_config, "# relaya: group=work\nHost moving\n    User remote\n").unwrap();
        let mut profile = sync_new_profile("work".into());
        profile.items = vec![SyncItem::SshConfig];
        profile.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        assert!(matches!(
            sync_import(profile, paths(local.path()), None, shared.path().display().to_string()),
            Err(CoreError::Io(_))
        ));
        assert_eq!(fs::read(&local_config).unwrap(), original);
        assert_eq!(fs::read(&backup).unwrap(), b"prior backup");
        assert!(!local.path().join("sync").exists());
    }

    #[test]
    fn regression_group_move_is_not_a_deletion() {
        let local = tempfile::tempdir().unwrap();
        let remote = tempfile::tempdir().unwrap();
        let before =
            "# relaya: group=work\nHost remaining\n    User a\n\n# relaya: group=work\nHost moving\n    User b\n";
        let mut profile = sync_new_profile("work".into());
        profile.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        let export =
            || sync_export(profile.clone(), paths(local.path()), None, remote.path().display().to_string()).unwrap();
        fs::write(local.path().join("config"), before).unwrap();
        export();
        fs::write(local.path().join("config"), before.replace("group=work\nHost moving", "group=other\nHost moving"))
            .unwrap();
        export();
        assert!(!remote.path().join("relaya/deleted.json").exists());
        assert!(fs::read_to_string(remote.path().join("ssh/config")).unwrap().contains("Host moving"));
        sync_import(profile, paths(local.path()), None, remote.path().display().to_string()).unwrap();
        assert!(fs::read_to_string(local.path().join("config")).unwrap().contains("group=other\nHost moving"));
    }

    #[test]
    fn scoped_export_import() {
        let (a, repo, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::write(a.path().join("config"), CONFIG).unwrap();
        fs::write(a.path().join("tunnels.json"), r#"[{"autoStart":false,"hostAlias":"web","id":"T1","kind":"local","listenPort":1,"name":"w","targetHost":"x","targetPort":2},{"autoStart":false,"hostAlias":"nas","id":"T2","kind":"local","listenPort":3,"name":"n","targetHost":"y","targetPort":4}]"#).unwrap();
        let mut p = sync_new_profile("work".into());
        p.scope = SyncScope { all_hosts: false, groups: vec!["work".into()], hosts: vec![] };
        sync_export(p.clone(), paths(a.path()), None, repo.path().to_string_lossy().into()).unwrap();
        let exported = fs::read_to_string(repo.path().join("ssh/config")).unwrap();
        assert!(exported.contains("Host web") && !exported.contains("nas") && !exported.contains("github"));
        assert!(fs::read_to_string(repo.path().join("relaya/tunnels.json")).unwrap().contains("\"T1\""));
        fs::write(b.path().join("config"), "Host mine\n    HostName m\n").unwrap();
        let ch = sync_import(p.clone(), paths(b.path()), None, repo.path().to_string_lossy().into()).unwrap();
        assert!(ch.contains(&SyncItem::SshConfig) && ch.contains(&SyncItem::Tunnels));
        let merged = fs::read_to_string(b.path().join("config")).unwrap();
        assert!(merged.contains("Host mine") && merged.contains("Host web") && b.path().join("config.bak").exists());
        assert!(sync_import(p, paths(b.path()), None, repo.path().to_string_lossy().into()).unwrap().is_empty());
    }

    #[test]
    fn remote_validation() {
        for ok in [
            "https://github.com/me/cfg.git",
            "https://git@github.com/me/cfg.git",
            "ssh://git@host:2222/srv/cfg.git",
            "git@github.com:me/cfg.git",
            "host:cfg.git",
            "file:///srv/cfg.git",
            "/srv/cfg.git",
            "C:\\repos\\cfg",
            "C:/repos/cfg",
        ] {
            assert!(sync_validate_remote(ok.into()).is_ok(), "{ok}");
        }
        for bad in [
            "git://host/cfg",
            "ext::sh -c touch% /tmp/pwned",
            "fd::17",
            "EXT::sh",
            "-uhelp",
            "--upload-pack=touch x",
            "http://host/cfg",
            "file://relative/path",
            "ftp://host/x",
            "",
            "relative/path",
            "host:-oProxyCommand=x",
            "\u{7}git@h:x",
        ] {
            assert!(sync_validate_remote(bad.into()).is_err(), "{bad}");
        }
        let token = sync_validate_remote("https://me:ghp_secret@github.com/me/cfg.git".into()).unwrap_err().to_string();
        assert!(token.contains("пароль или токен"), "{token}");
        let msg = sync_validate_remote("ext::sh".into()).unwrap_err().to_string();
        assert_eq!(crate::localize::core_error_localized(msg).key, "Адрес репозитория не поддерживается: %@");
    }

    #[test]
    fn git_two_machines_conflict() {
        let bare = tempfile::tempdir().unwrap();
        assert!(std::process::Command::new("git")
            .args(["init", "-q", "--bare", "-b", "main"])
            .arg(bare.path())
            .status()
            .unwrap()
            .success());
        let (la, lb, ra, rb) = (
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
        );
        let (ra, rb) = (
            ra.path().join("repo").to_string_lossy().to_string(),
            rb.path().join("repo").to_string_lossy().to_string(),
        );
        let remote = bare.path().to_string_lossy().to_string();
        let p = sync_new_profile("all".into());
        fs::write(la.path().join("config"), "Host a\n    HostName 1\n").unwrap();
        assert_eq!(
            git_sync(ra.clone(), remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap(),
            SyncOutcome::Synced { pulled: false, imported: vec![] }
        );
        // Вторая машина: подтягивает с сервера (setUp сбрасывает на origin) и разносит.
        let out = git_sync(rb.clone(), remote.clone(), "B".into(), p.clone(), paths(lb.path()), None).unwrap();
        assert!(
            matches!(&out, SyncOutcome::Synced { imported, .. } if imported.contains(&SyncItem::SshConfig)),
            "{out:?}"
        );
        assert!(
            fs::read_to_string(Path::new(&rb).join("ssh/config")).unwrap().contains("Host a"),
            "пустой Mac не должен обнулять общий файл"
        );
        // Первое подключение разносит пришедшее само, без ручного sync_import.
        assert!(fs::read_to_string(lb.path().join("config")).unwrap().contains("Host a"));

        fs::write(la.path().join("config"), "Host a\n    HostName from-A\n").unwrap();
        git_sync(ra, remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap();
        fs::write(lb.path().join("config"), "Host a\n    HostName from-B\n").unwrap();
        let SyncOutcome::Conflict { conflicts } =
            git_sync(rb.clone(), remote.clone(), "B".into(), p.clone(), paths(lb.path()), None).unwrap()
        else {
            panic!("expected conflict")
        };
        assert_eq!(conflicts[0].path, "ssh/config");
        assert!(conflicts[0].mine.contains("from-B") && conflicts[0].theirs.contains("from-A"));
        git_resolve(rb.clone(), [("ssh/config".to_string(), false)].into(), p.clone(), paths(lb.path()), None).unwrap();
        assert!(fs::read_to_string(lb.path().join("config")).unwrap().contains("from-A"));
        assert_eq!(git_sync(rb, remote, "B".into(), p, paths(lb.path()), None).unwrap(), SyncOutcome::UpToDate);
    }

    #[test]
    fn folder_merges_three_way_and_reports_conflicts() {
        let (folder, a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let f = folder.path().to_string_lossy().to_string();
        let p = sync_new_profile("all".into());
        let none = std::collections::HashMap::new();
        fs::write(a.path().join("config"), "Host web\n    HostName 1.1.1.1\n").unwrap();
        assert!(matches!(
            folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap(),
            SyncOutcome::Synced { .. }
        ));
        // Вторая машина получает чужое и добавляет своё.
        fs::write(b.path().join("config"), "Host nas\n    HostName 2.2.2.2\n").unwrap();
        let out = folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap();
        assert!(matches!(out, SyncOutcome::Synced { pulled: true, .. }), "{out:?}");
        let cfg_b = fs::read_to_string(b.path().join("config")).unwrap();
        assert!(cfg_b.contains("1.1.1.1") && cfg_b.contains("2.2.2.2"), "{cfg_b}");
        // Без изменений — UpToDate.
        assert_eq!(
            folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap(),
            SyncOutcome::UpToDate
        );
        // Обе машины поменяли web по-разному — конфликт, папка не тронута.
        let _ = folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap();
        fs::write(a.path().join("config"), "Host web\n    HostName 9.9.9.9\n\nHost nas\n    HostName 2.2.2.2\n")
            .unwrap();
        assert!(matches!(
            folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap(),
            SyncOutcome::Synced { .. }
        ));
        fs::write(b.path().join("config"), cfg_b.replace("1.1.1.1", "5.5.5.5")).unwrap();
        let before = fs::read(folder.path().join("ssh/config")).unwrap();
        let SyncOutcome::Conflict { conflicts } =
            folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap()
        else {
            panic!("ожидался конфликт")
        };
        assert_eq!(conflicts.len(), 1);
        assert_eq!(conflicts[0].path, "ssh/config");
        assert!(conflicts[0].mine.contains("5.5.5.5") && conflicts[0].theirs.contains("9.9.9.9"));
        assert_eq!(fs::read(folder.path().join("ssh/config")).unwrap(), before);
        // Разрешение «из папки»: на b приходит 9.9.9.9.
        let keep: std::collections::HashMap<String, bool> = [("ssh/config".to_string(), false)].into();
        assert!(matches!(
            folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), keep).unwrap(),
            SyncOutcome::Synced { .. }
        ));
        assert!(fs::read_to_string(b.path().join("config")).unwrap().contains("9.9.9.9"));
    }

    #[test]
    fn broken_json_stops_sync_without_overwriting() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::create_dir_all(dir.path().join("relaya")).unwrap();
        fs::write(dir.path().join("relaya/tunnels.json"), "[]").unwrap();
        fs::write(a.path().join("tunnels.json"), "[{broken").unwrap();
        let p = sync_new_profile("all".into());
        let d = dir.path().to_string_lossy().to_string();
        assert!(matches!(sync_import(p.clone(), paths(a.path()), None, d.clone()), Err(CoreError::Json(_))));
        assert_eq!(fs::read_to_string(a.path().join("tunnels.json")).unwrap(), "[{broken");
        assert!(a.path().join("tunnels.json.bak").exists());
        assert!(matches!(sync_export(p, paths(a.path()), None, d), Err(CoreError::Json(_))));
        assert_eq!(fs::read_to_string(dir.path().join("relaya/tunnels.json")).unwrap(), "[]");
    }

    #[test]
    fn imported_mac_config_is_readable_by_local_ssh() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::create_dir_all(dir.path().join("ssh")).unwrap();
        fs::write(dir.path().join("ssh/config"), "Host m\n    IdentityFile ~/.ssh/k\n    UseKeychain yes\n").unwrap();
        sync_import(sync_new_profile("all".into()), paths(a.path()), None, dir.path().to_string_lossy().into())
            .unwrap();
        let cfg = fs::read_to_string(a.path().join("config")).unwrap();
        assert_eq!(cfg.starts_with("IgnoreUnknown UseKeychain\n"), !cfg!(target_os = "macos"), "{cfg}");
    }

    #[test]
    fn skipped_keys_are_reported() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::create_dir_all(dir.path().join("keys")).unwrap();
        fs::write(dir.path().join("keys/id_x.relaya-key"), key_encrypt(b"KEY".to_vec(), "right".into(), MIN_ROUNDS))
            .unwrap();
        let mut p = sync_new_profile("all".into());
        p.items.push(SyncItem::Keys);
        let d = dir.path().to_string_lossy().to_string();
        sync_import(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        assert_eq!(
            sync_take_skipped_keys(paths(a.path())),
            vec![SkippedKey { name: "id_x".into(), reason: KeySkipReason::NoPassphrase }]
        );
        assert!(sync_take_skipped_keys(paths(a.path())).is_empty(), "отдаётся один раз");
        // Неверный пароль не роняет импорт.
        sync_import(p.clone(), paths(a.path()), Some("wrong".into()), d.clone()).unwrap();
        assert_eq!(sync_take_skipped_keys(paths(a.path()))[0].reason, KeySkipReason::WrongPassphrase);
        sync_import(p, paths(a.path()), Some("right".into()), d).unwrap();
        assert!(sync_take_skipped_keys(paths(a.path())).is_empty());
        assert_eq!(fs::read(a.path().join("id_x")).unwrap(), b"KEY");
    }

    #[test]
    fn default_and_publess_keys_are_exported() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::write(a.path().join("config"), "Host plain\n    HostName 1\n\nHost named\n    IdentityFile ~/.ssh/work\n")
            .unwrap();
        fs::write(a.path().join("id_ed25519"), b"DEFAULT").unwrap();
        fs::write(a.path().join("work"), b"WORK").unwrap(); // без work.pub
        fs::write(a.path().join("stray"), b"STRAY").unwrap();
        let mut p = sync_new_profile("all".into());
        p.items.push(SyncItem::Keys);
        let d = dir.path().to_string_lossy().to_string();
        sync_export(p.clone(), paths(a.path()), Some("pw".into()), d.clone()).unwrap();
        let keys = dir.path().join("keys");
        let exported = fs::read(keys.join("id_ed25519.relaya-key")).unwrap();
        assert_eq!(&exported[..5], b"RLYK1");
        assert_eq!(&exported[21..25], &600_000u32.to_be_bytes());
        assert!(keys.join("work.relaya-key").exists(), ".pub рядом не обязателен");
        assert!(!keys.join("work.pub").exists());
        assert!(!keys.join("stray.relaya-key").exists(), "ключ, которым не пользуется ни один хост, не выгружается");
        assert_eq!(sync_unexported_keys(paths(a.path())), UnexportedKeys::default());
    }

    #[test]
    fn unexported_keys_are_reported() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        fs::write(a.path().join("config"), "Host h\n    IdentityFile ~/.ssh/gone\n").unwrap();
        let mut p = sync_new_profile("all".into());
        p.items.push(SyncItem::Keys);
        let d = dir.path().to_string_lossy().to_string();
        sync_export(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        assert_eq!(
            sync_unexported_keys(paths(a.path())),
            UnexportedKeys { no_passphrase: true, missing: vec!["gone".into()] }
        );
        fs::write(a.path().join("gone"), b"K").unwrap();
        sync_export(p, paths(a.path()), Some("pw".into()), d).unwrap();
        assert_eq!(sync_unexported_keys(paths(a.path())), UnexportedKeys::default());
    }

    #[test]
    fn wrong_passphrase_keeps_import_pending() {
        let (a, repo) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let git = |args: &[&str]| {
            assert!(std::process::Command::new("git").arg("-C").arg(repo.path()).args(args).status().unwrap().success())
        };
        git(&["init", "-q"]);
        fs::create_dir_all(repo.path().join("keys")).unwrap();
        fs::write(repo.path().join("keys/id_x.relaya-key"), key_encrypt(b"KEY".to_vec(), "right".into(), MIN_ROUNDS))
            .unwrap();
        git(&["add", "-A"]);
        git(&["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "-m", "k"]);
        let mut p = sync_new_profile("all".into());
        p.items.push(SyncItem::Keys);
        let g = Git { repo: repo.path().to_path_buf() };
        g.import_if_new(p.clone(), paths(a.path()), Some("wrong".into())).unwrap();
        assert!(!g.marker().exists(), "неверный пароль — импорт не помечается выполненным");
        g.import_if_new(p, paths(a.path()), Some("right".into())).unwrap();
        assert!(g.marker().exists());
        assert_eq!(fs::read(a.path().join("id_x")).unwrap(), b"KEY");
    }

    #[test]
    fn deletions_travel_via_tombstones() {
        let bare = tempfile::tempdir().unwrap();
        assert!(std::process::Command::new("git")
            .args(["init", "-q", "--bare", "-b", "main"])
            .arg(bare.path())
            .status()
            .unwrap()
            .success());
        let (la, lb, ra, rb) = (
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
            tempfile::tempdir().unwrap(),
        );
        let (ra, rb) = (
            ra.path().join("repo").to_string_lossy().to_string(),
            rb.path().join("repo").to_string_lossy().to_string(),
        );
        let remote = bare.path().to_string_lossy().to_string();
        let p = sync_new_profile("all".into());
        fs::write(la.path().join("config"), "Host keep\n    HostName 1\n\nHost openwrt\n    HostName 192.168.1.1\n")
            .unwrap();
        fs::write(
            la.path().join("snippets.json"),
            r#"[{"command":"ls","id":"S1","name":"a","tags":[]},{"command":"df","id":"S2","name":"b","tags":[]}]"#,
        )
        .unwrap();
        git_sync(ra.clone(), remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap();
        git_sync(rb.clone(), remote.clone(), "B".into(), p.clone(), paths(lb.path()), None).unwrap();
        assert!(fs::read_to_string(lb.path().join("config")).unwrap().contains("openwrt"));

        // B удаляет openwrt и сниппет S2 — после синхронизации их нет ни в общем, ни на A.
        fs::write(lb.path().join("config"), "Host keep\n    HostName 1\n").unwrap();
        fs::write(lb.path().join("snippets.json"), r#"[{"command":"ls","id":"S1","name":"a","tags":[]}]"#).unwrap();
        git_sync(rb.clone(), remote.clone(), "B".into(), p.clone(), paths(lb.path()), None).unwrap();
        assert!(!fs::read_to_string(Path::new(&rb).join("ssh/config")).unwrap().contains("openwrt"));
        assert!(fs::read_to_string(Path::new(&rb).join(tombstones::FILE)).unwrap().contains("openwrt"));
        git_sync(ra.clone(), remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap();
        let cfg_a = fs::read_to_string(la.path().join("config")).unwrap();
        assert!(!cfg_a.contains("openwrt") && cfg_a.contains("Host keep"), "{cfg_a}");
        assert!(!fs::read_to_string(la.path().join("snippets.json")).unwrap().contains("S2"));
        // Повторная синхронизация ничего не возвращает.
        git_sync(rb.clone(), remote.clone(), "B".into(), p.clone(), paths(lb.path()), None).unwrap();
        git_sync(ra.clone(), remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap();
        assert!(!fs::read_to_string(la.path().join("config")).unwrap().contains("openwrt"));
        assert!(!fs::read_to_string(lb.path().join("config")).unwrap().contains("openwrt"));

        // Пустая машина ничего не стирает.
        let (lc, rc) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let rc = rc.path().join("repo").to_string_lossy().to_string();
        git_sync(rc.clone(), remote.clone(), "C".into(), p.clone(), paths(lc.path()), None).unwrap();
        fs::write(lc.path().join("config"), "").unwrap();
        git_sync(rc, remote.clone(), "C".into(), p.clone(), paths(lc.path()), None).unwrap();
        git_sync(ra.clone(), remote.clone(), "A".into(), p.clone(), paths(la.path()), None).unwrap();
        assert!(fs::read_to_string(la.path().join("config")).unwrap().contains("Host keep"));
    }

    #[test]
    fn agent_policy_is_merged_not_replaced() {
        let (a, b, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let p = sync_new_profile("all".into());
        let mut p = p;
        p.items.push(SyncItem::Agents);
        fs::write(a.path().join("mcp.json"), r#"{"defaultMode":"trusted","enabled":true,"hosts":{"web":"confirm"},"grants":{"web":{"mode":"trusted","until":9e9}}}"#).unwrap();
        fs::write(b.path().join("mcp.json"), r#"{"defaultMode":"readOnly","enabled":false,"hosts":{"nas":"off"}}"#)
            .unwrap();
        let d = dir.path().to_string_lossy().to_string();
        sync_export(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        assert!(!fs::read_to_string(dir.path().join("relaya/mcp.json")).unwrap().contains("grants"));
        sync_import(p.clone(), paths(b.path()), None, d.clone()).unwrap();
        let m = crate::mcp::mcp_policy_decode(fs::read_to_string(b.path().join("mcp.json")).unwrap());
        assert!(!m.enabled && m.default_mode == crate::mcp::McpMode::ReadOnly, "свои переключатели не меняются");
        // web: readOnly → confirm — расширение, ждёт подтверждения.
        assert!(!m.hosts.contains_key("web") && m.hosts["nas"] == crate::mcp::McpMode::Off);
        assert!(m.grants.is_none());
        let esc = sync_take_agent_escalations(paths(b.path()));
        assert_eq!(esc.len(), 1);
        assert_eq!((esc[0].host.as_str(), esc[0].to), ("web", Some(crate::mcp::McpMode::Confirm)));
        sync_apply_agent_escalations(paths(b.path()), true).unwrap();
        let m = crate::mcp::mcp_policy_decode(fs::read_to_string(b.path().join("mcp.json")).unwrap());
        assert_eq!(m.hosts["web"], crate::mcp::McpMode::Confirm);
        assert!(sync_take_agent_escalations(paths(b.path())).is_empty());
    }

    #[test]
    fn declined_agent_escalation_is_not_asked_again() {
        let (a, b, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let mut p = sync_new_profile("all".into());
        p.items.push(SyncItem::Agents);
        fs::write(a.path().join("mcp.json"), r#"{"defaultMode":"confirm","enabled":true,"hosts":{"web":"trusted"},"allow":{"*":["systemctl restart *"]}}"#).unwrap();
        fs::write(b.path().join("mcp.json"), r#"{"defaultMode":"readOnly","enabled":true,"hosts":{}}"#).unwrap();
        let d = dir.path().to_string_lossy().to_string();
        sync_export(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        sync_import(p.clone(), paths(b.path()), None, d.clone()).unwrap();
        assert_eq!(sync_take_agent_escalations(paths(b.path())).len(), 2);
        sync_apply_agent_escalations(paths(b.path()), false).unwrap();
        let m = crate::mcp::mcp_policy_decode(fs::read_to_string(b.path().join("mcp.json")).unwrap());
        assert!(m.hosts.is_empty() && m.allow.is_none());
        sync_import(p, paths(b.path()), None, d).unwrap();
        assert!(sync_take_agent_escalations(paths(b.path())).is_empty());
    }

    #[test]
    fn mass_and_future_deletions_wait_for_confirmation() {
        let (a, dir) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let p = sync_new_profile("all".into());
        let hosts: String = (0..6).map(|i| format!("Host h{i}\n    HostName 10.0.0.{i}\n\n")).collect();
        fs::write(a.path().join("config"), &hosts).unwrap();
        let d = dir.path().to_string_lossy().to_string();
        sync_export(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        sync_import(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        // Подделка: удалить 5 хостов «из будущего».
        let fake: Vec<Tombstone> = (0..5)
            .map(|i| Tombstone {
                kind: "host".into(),
                key: format!("h{i}"),
                deleted_at: "2099-01-01T00:00:00.000Z".into(),
                machine: "evil".into(),
                revived_at: None,
                raw_deleted_at: String::new(),
            })
            .collect();
        fs::create_dir_all(dir.path().join("relaya")).unwrap();
        fs::write(dir.path().join(tombstones::FILE), encode_sorted(&fake)).unwrap();
        assert!(tombstones::load(dir.path()).unwrap().iter().all(|t| t.deleted_at.as_str() < "2099"));
        sync_import(p.clone(), paths(a.path()), None, d.clone()).unwrap();
        assert_eq!(
            fs::read_to_string(a.path().join("config")).unwrap().trim_end(),
            hosts.trim_end(),
            "ничего не удалено без подтверждения"
        );
        let pending = sync_take_pending_deletions(paths(a.path()));
        assert_eq!(pending.len(), 5);
        let recreated = hosts.replace("10.0.0.0", "192.0.2.10");
        fs::remove_file(a.path().join("config")).unwrap();
        fs::write(a.path().join("config"), &recreated).unwrap();
        assert!(
            sync_apply_deletions(paths(a.path()), vec![DeletionKey { kind: "host".into(), key: "h0".into() }]).is_err()
        );
        assert_eq!(fs::read_to_string(a.path().join("config")).unwrap(), recreated);
        assert_eq!(sync_take_pending_deletions(paths(a.path())), pending);
        sync_apply_deletions(paths(a.path()), vec![]).unwrap();
        sync_import(p, paths(a.path()), None, d).unwrap();
        assert!(sync_take_pending_deletions(paths(a.path())).is_empty());
        assert!(fs::read_to_string(a.path().join("config")).unwrap().contains("Host h1\n"));
    }

    #[test]
    fn edit_after_delete_wins_and_tombstones_merge() {
        let (folder, a, b) = (tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap(), tempfile::tempdir().unwrap());
        let f = folder.path().to_string_lossy().to_string();
        let p = sync_new_profile("all".into());
        let none = std::collections::HashMap::new();
        fs::write(a.path().join("config"), "Host x\n    HostName 1\n\nHost y\n    HostName 2\n").unwrap();
        folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap();
        folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap();
        // A удаляет x, B тем временем правит x: на общем файле конфликт; «оставить своё» — правка побеждает и
        // возвращается на A, надгробие воскрешено.
        fs::write(a.path().join("config"), "Host y\n    HostName 2\n").unwrap();
        folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap();
        fs::write(b.path().join("config"), "Host x\n    HostName 9\n\nHost y\n    HostName 2\n").unwrap();
        let SyncOutcome::Conflict { conflicts } =
            folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap()
        else {
            panic!("ожидался конфликт")
        };
        assert_eq!(
            conflicts.iter().map(|c| c.path.as_str()).collect::<Vec<_>>(),
            ["ssh/config"],
            "deleted.json сливается сам"
        );
        let keep: std::collections::HashMap<String, bool> = [("ssh/config".to_string(), true)].into();
        folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), keep).unwrap();
        assert!(fs::read_to_string(b.path().join("config")).unwrap().contains("HostName 9"));
        folder_sync_merge(p.clone(), paths(a.path()), None, f.clone(), none.clone()).unwrap();
        assert!(fs::read_to_string(a.path().join("config")).unwrap().contains("HostName 9"));
        folder_sync_merge(p.clone(), paths(b.path()), None, f.clone(), none.clone()).unwrap();
        assert!(
            fs::read_to_string(b.path().join("config")).unwrap().contains("HostName 9"),
            "воскрешённое не удаляется снова"
        );

        let t = |k: &str, at: &str, rev: Option<&str>| Tombstone {
            kind: "host".into(),
            key: k.into(),
            deleted_at: at.into(),
            machine: "m".into(),
            revived_at: rev.map(Into::into),
            raw_deleted_at: at.into(),
        };
        let enc = |v: Vec<Tombstone>| encode_sorted(&v);
        let merged = tombstones::merge_text(
            &enc(vec![t("a", "2026-01-01T00:00:00Z", None)]),
            &enc(vec![t("b", "2026-01-02T00:00:00Z", None)]),
        );
        assert!(merged.contains("\"a\"") && merged.contains("\"b\""));
        // Позднее событие побеждает: воскрешение после удаления сохраняется при слиянии.
        let m = tombstones::merge_text(
            &enc(vec![t("a", "2026-01-01T00:00:00Z", Some("2026-01-03T00:00:00Z"))]),
            &enc(vec![t("a", "2026-01-01T00:00:00Z", None)]),
        );
        assert!(m.contains("revivedAt"));
    }
}

// MARK: - Удаления (надгробия)

/// Что лежит локально для профиля: (вид, ключ) → хеш содержимого. Хосты — по алиасу, остальное — по id.
type Items = std::collections::BTreeMap<(String, String), String>;

fn digest(s: &str) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(s.as_bytes()).iter().take(8).map(|b| format!("{b:02x}")).collect()
}

fn local_items(profile: &SyncProfile, paths: &SyncPaths) -> Result<Items, CoreError> {
    let text = if profile.tracks_local_config(&profile.effective_items()) {
        read_config(&paths.config())?.unwrap_or_default()
    } else {
        String::new()
    };
    collect_items(profile, paths, &text, &mut HashSet::new())
}

fn collect_items(
    profile: &SyncProfile,
    paths: &SyncPaths,
    text: &str,
    present: &mut HashSet<(String, String)>,
) -> Result<Items, CoreError> {
    let items = profile.effective_items();
    let mut out = Items::new();
    let hosts = parse_config(text.to_owned());
    present.extend(hosts.iter().map(|h| ("host".into(), h.alias.clone())));
    let hosts: Vec<_> = hosts.into_iter().filter(|h| profile.contains(h) && !h.is_git_service()).collect();
    let aliases_set: HashSet<String> = hosts.iter().map(|h| h.alias.clone()).collect();
    if items.contains(&SyncItem::SshConfig) {
        let doc = Document::new(text);
        for h in &hosts {
            out.insert(("host".into(), h.alias.clone()), digest(&doc.current_lines(&h.alias).join("\n")));
        }
    }
    let read_list = |name: &str| -> Result<Vec<serde_json::Value>, CoreError> {
        match fs::read_to_string(paths.support(name)) {
            Ok(j) => try_decode_list(&j).map_err(|e| broken(name, e)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(vec![]),
            Err(e) => Err(e.into()),
        }
    };
    let id = |v: &serde_json::Value| v.get("id").and_then(|x| x.as_str()).unwrap_or("").to_string();
    if items.contains(&SyncItem::Snippets) {
        for v in read_list("snippets.json")? {
            out.insert(("snippet".into(), id(&v)), digest(&encode_sorted(&v)));
        }
    }
    if items.contains(&SyncItem::Tunnels) {
        for v in read_list("tunnels.json")? {
            present.insert(("tunnel".into(), id(&v)));
            if v.get("hostAlias").and_then(|x| x.as_str()).map(|a| aliases_set.contains(a)).unwrap_or(false) {
                out.insert(("tunnel".into(), id(&v)), digest(&encode_sorted(&v)));
            }
        }
    }
    if items.contains(&SyncItem::Desktops) {
        for v in read_list("desktops.json")? {
            present.insert(("desktop".into(), id(&v)));
            let ok = profile.scope.all_hosts
                || v.get("group")
                    .and_then(|x| x.as_str())
                    .map(|g| profile.scope.groups.iter().any(|x| x == g))
                    .unwrap_or(false)
                || v.get("viaSSHHost").and_then(|x| x.as_str()).map(|a| aliases_set.contains(a)).unwrap_or(false);
            if ok {
                out.insert(("desktop".into(), id(&v)), digest(&encode_sorted(&v)));
            }
        }
    }
    Ok(out)
}

/// Удаление, пришедшее с другой машины и ждущее подтверждения (слишком много за раз).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize, uniffi::Record)]
#[serde(rename_all = "camelCase")]
pub struct PendingDeletion {
    /// host, snippet, tunnel или desktop.
    pub kind: String,
    /// Алиас хоста или id элемента.
    pub key: String,
    /// Что показать пользователю: алиас или имя.
    pub name: String,
    pub deleted_at: String,
    pub machine: String,
}

#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct DeletionKey {
    pub kind: String,
    pub key: String,
}

/// Удаления, отложенные до подтверждения (последний импорт хотел удалить слишком много сразу).
/// Список остаётся, пока клиент не вызовет `sync_apply_deletions`.
#[uniffi::export]
pub fn sync_take_pending_deletions(paths: SyncPaths) -> Vec<PendingDeletion> {
    tombstones::take_pending(&paths)
}

/// Применить подтверждённые пользователем удаления (пустой список — отклонить все). Отклонённые не спрашиваются
/// снова, пока другая машина не удалит элемент заново. Перед удалением — бэкап файлов с датой.
#[uniffi::export]
pub fn sync_apply_deletions(paths: SyncPaths, confirmed: Vec<DeletionKey>) -> Result<Vec<SyncItem>, CoreError> {
    tombstones::apply_confirmed(&paths, &confirmed)
}

/// Запись в `relaya/deleted.json`: когда элемент удалили и, если правили потом, когда «воскресили».
/// Действует более позднее из двух событий, поэтому записи двух машин сливаются без конфликтов.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Tombstone {
    pub kind: String,
    pub key: String,
    pub deleted_at: String,
    pub machine: String,
    #[serde(skip_serializing_if = "Option::is_none", default)]
    pub revived_at: Option<String>,
    /// deletedAt как в файле, до поправки на время из будущего: по нему запоминается отказ пользователя.
    #[serde(skip, default)]
    pub raw_deleted_at: String,
}

impl Tombstone {
    fn dead(&self) -> bool {
        self.revived_at.as_deref().map(|r| r < self.deleted_at.as_str()).unwrap_or(true)
    }
    /// Последнее событие записи: удаление или воскрешение.
    fn last(&self) -> &str {
        self.revived_at.as_deref().filter(|r| *r > self.deleted_at.as_str()).unwrap_or(&self.deleted_at)
    }
}

fn has_dead_hosts(tombs: &[Tombstone]) -> bool {
    tombs.iter().any(|t| t.kind == "host" && t.dead())
}

fn scoped_dead_hosts(profile: &SyncProfile, text: &str, tombs: &[Tombstone]) -> Result<HashSet<String>, CoreError> {
    let dead: HashSet<_> = tombs.iter().filter(|t| t.kind == "host" && t.dead()).map(|t| t.key.as_str()).collect();
    if dead.is_empty() || !profile.effective_items().contains(&SyncItem::SshConfig) {
        return Ok(HashSet::new());
    }
    let selected: HashSet<_> = parse_config(text.to_owned())
        .into_iter()
        .filter(|h| dead.contains(h.alias.as_str()) && profile.contains(h) && !h.is_git_service())
        .map(|h| h.alias)
        .collect();
    validate_host_blocks(text, &selected.iter().map(|name| name.to_ascii_lowercase()).collect())?;
    Ok(selected)
}

pub(crate) mod tombstones {
    use super::*;

    pub(crate) const FILE: &str = "relaya/deleted.json";
    /// Записи старше этого срока уже разошлись по машинам и удаляются.
    const KEEP_DAYS: i64 = 90;

    /// Снимок после прошлой синхронизации: (вид, ключ) → (хеш, когда хеш последний раз менялся).
    type Snapshot = std::collections::BTreeMap<(String, String), (String, String)>;

    /// ISO 8601 в UTC с миллисекундами: строки сравниваются по времени.
    fn now() -> String {
        chrono::Utc::now().format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string()
    }

    fn machine() -> String {
        std::env::var("COMPUTERNAME").or_else(|_| std::env::var("HOSTNAME")).unwrap_or_else(|_| "unknown".into())
    }

    fn snapshot_file(profile: &SyncProfile, paths: &SyncPaths) -> PathBuf {
        Path::new(&paths.support).join("sync").join(&profile.id).join("known.json")
    }

    fn load_snapshot(profile: &SyncProfile, paths: &SyncPaths) -> Snapshot {
        let list: Vec<(String, String, String, String)> = fs::read_to_string(snapshot_file(profile, paths))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        list.into_iter().map(|(k, key, h, at)| ((k, key), (h, at))).collect()
    }

    /// Запомнить локальное состояние; `keep` — ключи, которые остаются в снимке до импорта (свежие удаления).
    pub(crate) fn save_snapshot(
        profile: &SyncProfile,
        paths: &SyncPaths,
        local: &Items,
        keep: &[Tombstone],
    ) -> Result<(), CoreError> {
        let old = load_snapshot(profile, paths);
        let t = now();
        let mut snap: Snapshot = local
            .iter()
            .map(|(k, h)| {
                let at = old.get(k).filter(|(oh, _)| oh == h).map(|(_, at)| at.clone()).unwrap_or_else(|| t.clone());
                (k.clone(), (h.clone(), at))
            })
            .collect();
        for (k, v) in old {
            if !snap.contains_key(&k) && keep.iter().any(|x| x.dead() && x.kind == k.0 && x.key == k.1) {
                snap.insert(k, v);
            }
        }
        let f = snapshot_file(profile, paths);
        if let Some(d) = f.parent() {
            fs::create_dir_all(d)?;
        }
        let list: Vec<(&String, &String, &String, &String)> =
            snap.iter().map(|((k, key), (h, at))| (k, key, h, at)).collect();
        fs::write(f, serde_json::to_string(&list)?)?;
        Ok(())
    }

    /// Время из будущего (чужие часы или подделка) не даёт приоритета: позже «сейчас + 5 минут» — считается «сейчас».
    pub(crate) fn load(dir: &Path) -> Result<Vec<Tombstone>, CoreError> {
        let mut tombs: Vec<Tombstone> = match fs::read_to_string(dir.join(FILE)) {
            Ok(s) => try_decode_list(&s).map_err(|e| broken_shared(FILE, e))?,
            Err(_) => vec![],
        };
        let limit = (chrono::Utc::now() + chrono::Duration::minutes(5)).format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        let t = now();
        for x in &mut tombs {
            x.raw_deleted_at = x.deleted_at.clone();
            if x.deleted_at > limit {
                x.deleted_at = t.clone();
            }
            if x.revived_at.as_deref().map(|r| r > limit.as_str()).unwrap_or(false) {
                x.revived_at = Some(t.clone());
            }
        }
        Ok(tombs)
    }

    /// Слить записи: по каждому ключу — с самым поздним событием.
    pub(crate) fn union(a: Vec<Tombstone>, b: Vec<Tombstone>) -> Vec<Tombstone> {
        let mut m: std::collections::BTreeMap<(String, String), Tombstone> = Default::default();
        for t in a.into_iter().chain(b) {
            let k = (t.kind.clone(), t.key.clone());
            match m.get(&k) {
                Some(o) if o.last() >= t.last() => {}
                _ => {
                    m.insert(k, t);
                }
            }
        }
        m.into_values().collect()
    }

    /// Слияние текстов `deleted.json` (git-конфликт, папка): union, база не нужна.
    pub(crate) fn merge_text(mine: &str, theirs: &str) -> String {
        let p = |s: &str| serde_json::from_str::<Vec<Tombstone>>(s).unwrap_or_default();
        encode_sorted(&union(p(mine), p(theirs)))
    }

    /// Записи для выгрузки: новые удаления (было в снимке, исчезло локально) и воскрешения (элемент здесь правили
    /// после удаления на другой машине — правка побеждает). Пустая машина ничего не хоронит.
    pub(crate) fn prepare(
        profile: &SyncProfile,
        paths: &SyncPaths,
        dir: &Path,
        local: &Items,
        present: &HashSet<(String, String)>,
    ) -> Result<Vec<Tombstone>, CoreError> {
        let known = load_snapshot(profile, paths);
        let mut tombs = load(dir)?;
        let t = now();
        for ((kind, key), _) in known.iter().filter(|(k, _)| !local.contains_key(*k) && !present.contains(*k)) {
            // Пропали разом все элементы вида — скорее пустой или сломанный файл, чем удаление.
            if !local.keys().any(|(k, _)| k == kind) {
                continue;
            }
            match tombs.iter_mut().find(|x| &x.kind == kind && &x.key == key) {
                Some(x) if x.dead() => {}
                Some(x) => {
                    x.deleted_at = t.clone();
                    x.revived_at = None;
                    x.machine = machine();
                }
                None => tombs.push(Tombstone {
                    kind: kind.clone(),
                    key: key.clone(),
                    deleted_at: t.clone(),
                    machine: machine(),
                    revived_at: None,
                    raw_deleted_at: t.clone(),
                }),
            }
        }
        for x in tombs.iter_mut().filter(|x| x.dead()) {
            let k = (x.kind.clone(), x.key.clone());
            let Some(h) = local.get(&k) else { continue };
            // Изменилось после удаления (или пришло позже) — воскрешаем.
            let changed_at = match known.get(&k) {
                Some((kh, at)) if kh == h => at.clone(),
                _ => t.clone(),
            };
            // Правка в ту же миллисекунду, что и удаление, считается более поздней: правка побеждает.
            if changed_at >= x.deleted_at {
                x.revived_at = Some(t.clone());
            }
        }
        let cutoff =
            (chrono::Utc::now() - chrono::Duration::days(KEEP_DAYS)).format("%Y-%m-%dT%H:%M:%S%.3fZ").to_string();
        tombs.retain(|x| x.last() >= cutoff.as_str());
        Ok(tombs)
    }

    /// Убрать похороненное из общих файлов и записать `deleted.json`.
    pub(crate) fn strip_shared(
        profile: &SyncProfile,
        dir: &Path,
        tombs: &mut Vec<Tombstone>,
        changed: &mut Vec<String>,
    ) -> Result<(), CoreError> {
        if tombs.is_empty() && !dir.join(FILE).exists() {
            return Ok(());
        }
        let gone = |kind: &str, key: &str| tombs.iter().any(|t| t.dead() && t.kind == kind && t.key == key);
        let text = if profile.effective_items().contains(&SyncItem::SshConfig) && has_dead_hosts(tombs) {
            read_config(&dir.join("ssh/config"))?
        } else {
            None
        };
        if let Some(text) = text {
            let selected = scoped_dead_hosts(profile, &text, tombs)?;
            let mut doc = Document::new(&text);
            let mut cut = false;
            for a in selected {
                while take_alias(&mut doc, &a).is_some() {
                    cut = true;
                }
            }
            if cut {
                while doc.lines.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
                    doc.lines.pop();
                }
                write_if_changed(dir, "ssh/config", doc.text().as_bytes(), changed)?;
            }
        }
        for (kind, rel) in [
            ("snippet", "relaya/snippets.json"),
            ("tunnel", "relaya/tunnels.json"),
            ("desktop", "relaya/desktops.json"),
        ] {
            if !tombs.iter().any(|t| t.dead() && t.kind == kind) {
                continue;
            }
            let Ok(j) = fs::read_to_string(dir.join(rel)) else { continue };
            let list: Vec<serde_json::Value> = try_decode_list(&j).map_err(|e| broken(rel, e))?;
            let kept: Vec<serde_json::Value> = list
                .iter()
                .filter(|v| !gone(kind, v.get("id").and_then(|x| x.as_str()).unwrap_or("")))
                .cloned()
                .collect();
            if kept.len() != list.len() {
                write_if_changed(dir, rel, encode_sorted(&kept).as_bytes(), changed)?;
            }
        }
        tombs.sort_by(|a, b| (&a.kind, &a.key).cmp(&(&b.kind, &b.key)));
        write_if_changed(dir, FILE, encode_sorted(&tombs).as_bytes(), changed)?;
        Ok(())
    }

    /// Порог: больше стольких удалений одного вида за раз (или больше этой доли) — только с подтверждения пользователя.
    const MAX_SILENT: usize = 3;
    const MAX_SILENT_SHARE: f64 = 0.2;

    fn pending_file(paths: &SyncPaths) -> PathBuf {
        paths.support("sync-pending-deletions.json")
    }
    fn dismissed_file(paths: &SyncPaths) -> PathBuf {
        paths.support("sync-dismissed-deletions.json")
    }

    /// Удалить локально то, что похоронено и не менялось здесь после удаления. Массовое удаление не применяется,
    /// а ждёт подтверждения: `sync_take_pending_deletions` / `sync_apply_deletions`.
    pub(crate) fn apply_locally(
        profile: &SyncProfile,
        paths: &SyncPaths,
        tombs: &[Tombstone],
    ) -> Result<Vec<SyncItem>, CoreError> {
        let items = profile.effective_items();
        if !tombs.iter().any(|t| {
            t.dead()
                && match t.kind.as_str() {
                    "host" => items.contains(&SyncItem::SshConfig),
                    "snippet" => items.contains(&SyncItem::Snippets),
                    "tunnel" => items.contains(&SyncItem::Tunnels),
                    "desktop" => items.contains(&SyncItem::Desktops),
                    _ => false,
                }
        }) {
            return Ok(vec![]);
        }
        let known = load_snapshot(profile, paths);
        let expected = if profile.tracks_local_config(&items) { read_config(&paths.config())? } else { None };
        let local = collect_items(profile, paths, expected.as_deref().unwrap_or_default(), &mut HashSet::new())?;
        let dismissed: Vec<(String, String, String)> = fs::read_to_string(dismissed_file(paths))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let mut doomed: Vec<&Tombstone> = Vec::new();
        for t in tombs.iter().filter(|t| t.dead()) {
            let k = (t.kind.clone(), t.key.clone());
            let unchanged = match (local.get(&k), known.get(&k)) {
                (Some(h), Some((kh, at))) => h == kh && at.as_str() < t.deleted_at.as_str(),
                _ => false,
            };
            // Пользователь уже отказался от этого удаления — не спрашивать снова, пока его не повторят.
            let refused =
                dismissed.iter().any(|(kind, key, at)| kind == &t.kind && key == &t.key && at == &t.raw_deleted_at);
            if unchanged && !refused {
                doomed.push(t);
            }
        }
        if doomed.is_empty() {
            return Ok(vec![]);
        }
        let mass = ["host", "snippet", "tunnel", "desktop"].iter().any(|kind| {
            let n = doomed.iter().filter(|t| t.kind == *kind).count();
            let total = local.keys().filter(|(k, _)| k == kind).count().max(1);
            n > MAX_SILENT || (n > 1 && n as f64 / total as f64 > MAX_SILENT_SHARE)
        });
        if mass {
            let names = display_names(paths, &doomed);
            let pending: Vec<PendingDeletion> = doomed
                .iter()
                .map(|t| PendingDeletion {
                    kind: t.kind.clone(),
                    key: t.key.clone(),
                    deleted_at: t.raw_deleted_at.clone(),
                    machine: t.machine.clone(),
                    name: names.get(&(t.kind.clone(), t.key.clone())).cloned().unwrap_or_else(|| t.key.clone()),
                })
                .collect();
            fs::create_dir_all(&paths.support)?;
            fs::write(pending_file(paths), encode_sorted(&pending))?;
            return Ok(vec![]);
        }
        let set: HashSet<(String, String)> = doomed.iter().map(|t| (t.kind.clone(), t.key.clone())).collect();
        remove_items(paths, &set, expected.as_deref())
    }

    /// Имена для диалога подтверждения: алиас хоста или поле `name` элемента.
    fn display_names(paths: &SyncPaths, doomed: &[&Tombstone]) -> std::collections::HashMap<(String, String), String> {
        let mut out = std::collections::HashMap::new();
        for (kind, name) in [("snippet", "snippets.json"), ("tunnel", "tunnels.json"), ("desktop", "desktops.json")] {
            if !doomed.iter().any(|t| t.kind == kind) {
                continue;
            }
            let Ok(j) = fs::read_to_string(paths.support(name)) else { continue };
            for v in try_decode_list::<serde_json::Value>(&j).unwrap_or_default() {
                if let (Some(id), Some(n)) =
                    (v.get("id").and_then(|x| x.as_str()), v.get("name").and_then(|x| x.as_str()))
                {
                    out.insert((kind.to_string(), id.to_string()), n.to_string());
                }
            }
        }
        out
    }

    /// Копия файла с датой перед удалением из него; хранится 10 последних.
    fn dated_backup(path: &Path) -> Result<(), CoreError> {
        if !path.exists() {
            return Ok(());
        }
        let stamp = chrono::Utc::now().format("%Y%m%d-%H%M%S");
        let name = path.file_name().map(|n| n.to_string_lossy().into_owned()).unwrap_or_default();
        let bak = path.with_file_name(format!("{name}.{stamp}.bak"));
        fs::copy(path, &bak).map_err(|e| CoreError::Io(format!("{}: {e}", bak.display())))?;
        set_private(&bak)?;
        if let Some(dir) = path.parent() {
            let mut old: Vec<PathBuf> = fs::read_dir(dir)
                .map(|r| {
                    r.flatten()
                        .map(|e| e.path())
                        .filter(|p| {
                            p.file_name()
                                .map(|n| {
                                    let n = n.to_string_lossy();
                                    n.starts_with(&format!("{name}.")) && n.ends_with(".bak")
                                })
                                .unwrap_or(false)
                        })
                        .collect()
                })
                .unwrap_or_default();
            old.sort();
            while old.len() > 10 {
                let _ = fs::remove_file(old.remove(0));
            }
        }
        Ok(())
    }

    /// Удалить элементы из локальных файлов: перед этим бэкап с датой (и config.bak для ~/.ssh/config).
    fn remove_items(
        paths: &SyncPaths,
        set: &HashSet<(String, String)>,
        expected: Option<&str>,
    ) -> Result<Vec<SyncItem>, CoreError> {
        let gone = |kind: &str, key: &str| set.contains(&(kind.to_string(), key.to_string()));
        let mut changed = Vec::new();
        let affected: HashSet<_> =
            set.iter().filter(|(k, _)| k == "host").map(|(_, a)| a.to_ascii_lowercase()).collect();
        if !affected.is_empty() {
            #[cfg(target_os = "macos")]
            let _guard = lock_config(paths)?;
            let current = read_config(&paths.config())?;
            if current.as_deref() != expected || current.is_none() {
                return Err(CoreError::Io("Конфигурация SSH изменилась: удаление отменено".into()));
            }
            let text = current.unwrap_or_default();
            validate_host_blocks(&text, &affected)?;
            let mut doc = Document::new(&text);
            let mut cut = false;
            for h in parse_config(text.clone()) {
                if gone("host", &h.alias) {
                    while take_alias(&mut doc, &h.alias).is_some() {
                        cut = true;
                    }
                }
            }
            if cut {
                while doc.lines.last().map(|l| l.trim().is_empty()).unwrap_or(false) {
                    doc.lines.pop();
                }
                let bak = Path::new(&paths.ssh).join("config.bak");
                fs::copy(paths.config(), &bak).map_err(|e| CoreError::Io(format!("config.bak: {e}")))?;
                set_private(&bak)?;
                dated_backup(&paths.config())?;
                write_private_atomic(&paths.config(), doc.text().as_bytes())?;
                changed.push(SyncItem::SshConfig);
            }
        }
        for (kind, name, item) in [
            ("snippet", "snippets.json", SyncItem::Snippets),
            ("tunnel", "tunnels.json", SyncItem::Tunnels),
            ("desktop", "desktops.json", SyncItem::Desktops),
        ] {
            if !set.iter().any(|(k, _)| k == kind) {
                continue;
            }
            let Ok(j) = fs::read_to_string(paths.support(name)) else { continue };
            let list: Vec<serde_json::Value> = try_decode_list(&j).map_err(|e| broken(name, e))?;
            let kept: Vec<serde_json::Value> = list
                .iter()
                .filter(|v| !gone(kind, v.get("id").and_then(|x| x.as_str()).unwrap_or("")))
                .cloned()
                .collect();
            if kept.len() != list.len() {
                dated_backup(&paths.support(name))?;
                write_atomic(&paths.support(name), encode_sorted(&kept).as_bytes())?;
                changed.push(item);
            }
        }
        Ok(changed)
    }

    pub(crate) fn take_pending(paths: &SyncPaths) -> Vec<PendingDeletion> {
        fs::read_to_string(pending_file(paths)).ok().and_then(|s| serde_json::from_str(&s).ok()).unwrap_or_default()
    }

    /// Применить подтверждённые; остальные из ожидающих — запомнить как отклонённые.
    pub(crate) fn apply_confirmed(paths: &SyncPaths, confirmed: &[DeletionKey]) -> Result<Vec<SyncItem>, CoreError> {
        if confirmed.iter().any(|c| c.kind == "host") {
            return Err(CoreError::Io(
                "Откройте актуальную карточку SSH-хоста и удалите его локально. Очередь удалений не изменена.".into(),
            ));
        }
        let pending = take_pending(paths);
        let ok = |p: &PendingDeletion| confirmed.iter().any(|c| c.kind == p.kind && c.key == p.key);
        let set: HashSet<(String, String)> =
            pending.iter().filter(|p| ok(p)).map(|p| (p.kind.clone(), p.key.clone())).collect();
        let mut dismissed: Vec<(String, String, String)> = fs::read_to_string(dismissed_file(paths))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        dismissed
            .extend(pending.iter().filter(|p| !ok(p)).map(|p| (p.kind.clone(), p.key.clone(), p.deleted_at.clone())));
        fs::create_dir_all(&paths.support)?;
        fs::write(dismissed_file(paths), serde_json::to_string(&dismissed)?)?;
        let _ = fs::remove_file(pending_file(paths));
        remove_items(paths, &set, None)
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn automatic_host_removal_rechecks_snapshot_before_backup() {
            let tmp = tempfile::tempdir().unwrap();
            let paths = SyncPaths { ssh: tmp.path().display().to_string(), support: tmp.path().display().to_string() };
            let expected = "Host a\n    User old\n\nHost other\n    User safe\n";
            let changed = expected.replace("User old", "User new");
            fs::write(paths.config(), &changed).unwrap();
            let set = [("host".into(), "a".into())].into_iter().collect();
            assert!(remove_items(&paths, &set, Some(expected)).is_err());
            assert_eq!(fs::read_to_string(paths.config()).unwrap(), changed);
            assert!(!tmp.path().join("config.bak").exists());
        }
    }
}
