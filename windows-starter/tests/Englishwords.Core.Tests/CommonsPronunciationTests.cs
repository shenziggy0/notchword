using Englishwords.Core.Audio;
using Xunit;

namespace Englishwords.Core.Tests;

public sealed class CommonsPronunciationTests
{
    [Fact]
    public void MediaAndAttributionUseTheOriginalWordAndTrustedHosts()
    {
        var result = CommonsPronunciation.GetUrls("HELLO");
        Assert.NotNull(result);
        Assert.Equal("https://upload.wikimedia.org/wikipedia/commons/transcoded/5/52/En-us-hello.ogg/En-us-hello.ogg.mp3",
            result.Value.Audio.AbsoluteUri);
        Assert.Equal("https://commons.wikimedia.org/wiki/File:En-us-hello.ogg", result.Value.Credit.AbsoluteUri);
        Assert.Equal(CommonsPronunciation.GetUrls("don't"), CommonsPronunciation.GetUrls("don’t"));
        Assert.Null(CommonsPronunciation.GetUrls("naïve"));
        Assert.Equal("naïve", CommonsPronunciation.PlaybackKey("naïve"));
        foreach (var input in new[] { "walk here", "apple/../../private", "foo@example.com", "a?key=secret", "长须鲸" })
            Assert.Null(CommonsPronunciation.GetUrls(input));
    }
}
