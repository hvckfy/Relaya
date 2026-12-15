using System;
using System.Collections.Generic;
using System.IO;
using System.Text;
using uniffi.relaya_core;

namespace Relaya.Data;

internal static class SshConfigFile
{
    internal sealed class StaleConfigException : InvalidOperationException
    {
        public StaleConfigException() : base("SSH configuration changed after preview.") { }
    }

    internal sealed class HostKeyBindingProposal
    {
        private readonly string path;
        private readonly byte[] original;
        private readonly byte[]? updated;

        private HostKeyBindingProposal(string path, byte[] original, byte[]? updated, string text)
        {
            this.path = path;
            this.original = original;
            this.updated = updated;
            Text = text;
        }

        public string Text { get; }
        public bool HasChanges => updated != null;

        public static HostKeyBindingProposal Create(string path, string key, string alias)
        {
            var original = File.ReadAllBytes(path);
            using var reader = new StreamReader(new MemoryStream(original), new UTF8Encoding(false));
            var text = reader.ReadToEnd();
            var encoding = reader.CurrentEncoding;
            var preamble = encoding.GetPreamble();
            if (!original.AsSpan().StartsWith(preamble)
                || !original.AsSpan(preamble.Length).SequenceEqual(encoding.GetBytes(text)))
                throw new InvalidDataException("SSH configuration cannot be saved without changing its encoding.");

            var proposed = RelayaCoreMethods.ConfigBindHostKeyChecked(text, key, alias);
            byte[]? updated = proposed == text ? null : [.. preamble, .. encoding.GetBytes(proposed)];
            return new HostKeyBindingProposal(path, original, updated, proposed);
        }

        public void EnsureCurrent()
        {
            byte[] current;
            try { current = File.ReadAllBytes(path); }
            catch (Exception e) when (e is FileNotFoundException or DirectoryNotFoundException)
            {
                throw new StaleConfigException();
            }
            if (!original.AsSpan().SequenceEqual(current)) throw new StaleConfigException();
        }

        public bool Save()
        {
            EnsureCurrent();
            if (updated == null) return false;

            var tmp = path + $".relaya-{Guid.NewGuid():N}.tmp";
            var options = new FileStreamOptions { Mode = FileMode.CreateNew, Access = FileAccess.Write, Share = FileShare.None };
            if (!OperatingSystem.IsWindows())
                options.UnixCreateMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            var staged = new FileStream(tmp, options);
            try
            {
                using (staged) staged.Write(updated);
                EnsureCurrent();
                File.Replace(tmp, path, path + ".relaya.bak", ignoreMetadataErrors: true);
                return true;
            }
            finally { File.Delete(tmp); }
        }
    }

    public static bool BindKey(string path, string text, string key, List<string> hosts)
    {
        var updated = RelayaCoreMethods.ConfigBindKeyChecked(text, key, hosts);
        if (updated == text) return false;
        Write(path, updated);
        return true;
    }

    // Как на Mac: атомарная запись с копией config.relaya.bak.
    public static void Write(string path, string text)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(path)!);
        var tmp = path + ".relaya.tmp";
        // Конфиг с Mac (UseKeychain): ядро ставит `IgnoreUnknown UseKeychain` в начало, иначе ssh.exe падает с 255.
        File.WriteAllText(tmp, RelayaCoreMethods.ConfigForPlatform(text, ConfigPlatform.Windows));
        if (File.Exists(path)) File.Replace(tmp, path, path + ".relaya.bak", ignoreMetadataErrors: true);
        else File.Move(tmp, path);
    }
}
