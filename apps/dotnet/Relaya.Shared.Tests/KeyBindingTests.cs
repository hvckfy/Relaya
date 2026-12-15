using System;
using System.IO;
using System.Text;
using Relaya.Data;
using uniffi.relaya_core;
using Xunit;

namespace Relaya.Shared.Tests;

public sealed class KeyBindingTests : IDisposable
{
    private const string Key = "~/.ssh/synthetic";
    private const string Backup = "# previous synthetic backup\r\n";
    private readonly DirectoryInfo root = Directory.CreateTempSubdirectory("relaya-key-binding-");
    private string Config => Path.Combine(root.FullName, "config");
    private string BackupPath => Config + ".relaya.bak";

    [Fact]
    public void RefusedBindingLeavesConfigAndBackupUntouched()
    {
        const string text = $"Host alpha\r\n    IdentityFile {Key}\r\nHost \"alpha\" peer\r\n    User two\r\n";
        var (configBytes, backupBytes, configTime) = Seed(text);
        Assert.Equal(new[] { "alpha" }, RelayaCoreMethods.ConfigKeyHosts(text, Key));

        Assert.ThrowsAny<CoreException>(() => SshConfigFile.BindKey(Config, File.ReadAllText(Config), Key, ["alpha"]));

        AssertUnchanged(configBytes, backupBytes, configTime);
    }

    [Fact]
    public void NoOpBindingLeavesConfigAndBackupUntouched()
    {
        const string text = $"Host alpha\r\n    IdentityFile {Key}\r\n    IdentitiesOnly yes\r\n    User one\r\n";
        var (configBytes, backupBytes, configTime) = Seed(text);

        Assert.False(SshConfigFile.BindKey(Config, File.ReadAllText(Config), Key, ["alpha"]));

        AssertUnchanged(configBytes, backupBytes, configTime);
    }

    [Theory]
    [InlineData("\n", false, "utf8")]
    [InlineData("\r\n", false, "utf8-bom")]
    [InlineData("\r\n", true, "utf16")]
    public void WizardSavesExactlyThePreviewAndKeepsUnrelatedBytes(string newline, bool finalNewline, string format)
    {
        var encoding = format == "utf16" ? Encoding.Unicode : new UTF8Encoding(format == "utf8-bom");
        var prefix = $"# déjà vu{newline}";
        var suffix = $"Host Kept{newline}\tIdentityFile \"{Key}\" # preserve  {newline}" +
            $"\tIdentitiesOnly no{newline}\tIdentityFile ~/.ssh/second{newline}\tUseKeychain yes{newline}" +
            $"Host kept{newline}\tUser unchanged" + (finalNewline ? newline : "");
        var source = $"{prefix}Host target{newline}    IdentityFile ~/.ssh/other{newline}    User one{newline}{suffix}";
        var expected = $"{prefix}Host target{newline}    IdentityFile {Key}{newline}    IdentitiesOnly yes{newline}" +
            $"    IdentityFile ~/.ssh/other{newline}    User one{newline}{suffix}";
        var (configBytes, backupBytes, configTime) = Seed(source, encoding);

        var proposal = SshConfigFile.HostKeyBindingProposal.Create(Config, Key, "target");

        Assert.True(proposal.HasChanges);
        Assert.Equal(expected, proposal.Text);
        AssertUnchanged(configBytes, backupBytes, configTime);
        proposal.EnsureCurrent();
        Assert.True(proposal.Save());

        Assert.Equal(Encode(expected, encoding), File.ReadAllBytes(Config));
        Assert.Equal(configBytes, File.ReadAllBytes(BackupPath));
        Assert.Empty(root.GetFiles("config.relaya*.tmp"));
    }

    [Theory]
    [InlineData("missing")]
    [InlineData("shared")]
    [InlineData("duplicate")]
    public void WizardRefusalDoesNotRotateBackup(string reason)
    {
        var text = reason switch
        {
            "missing" => "Host kept\r\n    User one\r\n",
            "shared" => "Host target peer\r\n    User one\r\n",
            _ => "Host target\r\n    User one\r\nHost TARGET\r\n    User two\r\n",
        };
        var (configBytes, backupBytes, configTime) = Seed(text);

        Assert.ThrowsAny<CoreException>(() => SshConfigFile.HostKeyBindingProposal.Create(Config, Key, "target"));

        AssertUnchanged(configBytes, backupBytes, configTime);
    }

    [Fact]
    public void WizardNoOpDoesNotRotateBackup()
    {
        const string text = $"Host target\r\n    IdentityFile {Key}\r\n    IdentitiesOnly yes";
        var (configBytes, backupBytes, configTime) = Seed(text, new UTF8Encoding(true));
        var proposal = SshConfigFile.HostKeyBindingProposal.Create(Config, Key, "target");

        Assert.False(proposal.HasChanges);
        Assert.Equal(text, proposal.Text);
        proposal.EnsureCurrent();
        Assert.False(proposal.Save());

        AssertUnchanged(configBytes, backupBytes, configTime);
    }

    [Fact]
    public void WizardReplacementDoesNotGrantUnixGroupOrOtherAccess()
    {
        if (OperatingSystem.IsWindows()) return;
        const UnixFileMode ownerOnly = UnixFileMode.UserRead | UnixFileMode.UserWrite;
        Seed("Host target\n    User one\n");
        File.SetUnixFileMode(Config, ownerOnly | UnixFileMode.GroupRead | UnixFileMode.OtherRead);
        var proposal = SshConfigFile.HostKeyBindingProposal.Create(Config, Key, "target");

        Assert.True(proposal.Save());

        Assert.Equal((UnixFileMode)0, File.GetUnixFileMode(Config) & ~ownerOnly);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public void WizardRejectsStalePreviewEvenIfDecodedTextIsUnchanged(bool noOp)
    {
        var text = noOp ? $"Host target\r\n    IdentityFile {Key}\r\n    IdentitiesOnly yes" : "Host target\r\n    User one";
        var (_, backupBytes, configTime) = Seed(text);
        var proposal = SshConfigFile.HostKeyBindingProposal.Create(Config, Key, "target");
        Assert.Equal(!noOp, proposal.HasChanges);
        proposal.EnsureCurrent();

        var externalEdit = Encode(text, new UTF8Encoding(true));
        File.WriteAllBytes(Config, externalEdit);
        File.SetLastWriteTimeUtc(Config, configTime);
        Assert.Equal(text, File.ReadAllText(Config));
        Assert.Throws<SshConfigFile.StaleConfigException>(proposal.EnsureCurrent);
        Assert.Throws<SshConfigFile.StaleConfigException>(() => proposal.Save());

        AssertUnchanged(externalEdit, backupBytes, configTime);
    }

    private static byte[] Encode(string text, Encoding encoding) => [.. encoding.GetPreamble(), .. encoding.GetBytes(text)];

    private (byte[] Config, byte[] Backup, DateTime ConfigTime) Seed(string text, Encoding? encoding = null)
    {
        File.WriteAllBytes(Config, Encode(text, encoding ?? new UTF8Encoding(false)));
        File.WriteAllText(BackupPath, Backup);
        File.SetLastWriteTimeUtc(Config, new DateTime(2000, 1, 1, 0, 0, 0, DateTimeKind.Utc));
        return (File.ReadAllBytes(Config), File.ReadAllBytes(BackupPath), File.GetLastWriteTimeUtc(Config));
    }

    private void AssertUnchanged(byte[] configBytes, byte[] backupBytes, DateTime configTime)
    {
        Assert.Equal(configBytes, File.ReadAllBytes(Config));
        Assert.Equal(backupBytes, File.ReadAllBytes(BackupPath));
        Assert.Equal(configTime, File.GetLastWriteTimeUtc(Config));
        Assert.Empty(root.GetFiles("config.relaya*.tmp"));
    }

    public void Dispose() => root.Delete(recursive: true);
}
