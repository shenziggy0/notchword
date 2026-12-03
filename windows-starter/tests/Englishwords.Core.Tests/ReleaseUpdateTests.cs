using System.Text.Json;
using Englishwords.Core.Updates;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class ReleaseUpdateTests
{
    [Fact]
    public void LatestWindowsPackageSkipsMacOnlyRelease()
    {
        var root = new DirectoryInfo(AppContext.BaseDirectory);
        while (root != null && !File.Exists(Path.Combine(root.FullName, "tests/update-check/releases.json")))
            root = root.Parent;
        Assert.NotNull(root);
        var json = File.ReadAllText(Path.Combine(root.FullName, "tests/update-check/releases.json"));
        var releases = JsonSerializer.Deserialize<WindowsRelease[]>(json)!;
        Assert.Equal(new Version(0, 6, 0), releases.Max(r => r.PackageVersion));
    }
}
