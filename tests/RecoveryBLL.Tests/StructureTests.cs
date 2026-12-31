using System.Buffers.Binary;
using RecoveryBLL.Fingerprinting;

namespace RecoveryBLL.Tests;

/// <summary>Damaged or unusual files that the structure checks must not crash on or misjudge.</summary>
public class StructureTests
{
    static string? Problem(byte[] file, string ext)
    {
        using var s = new MemoryStream(file);
        return ImageIntegrity.Problem(s, ext);
    }

    [Theory]
    [InlineData(ulong.MaxValue)]
    [InlineData((ulong)long.MaxValue)]
    public void Mp4_box_with_an_impossible_size_is_broken_not_a_crash(ulong size)
    {
        var file = new byte[96];
        BinaryPrimitives.WriteUInt32BigEndian(file, 16);
        "ftyp"u8.CopyTo(file.AsSpan(4));
        BinaryPrimitives.WriteUInt32BigEndian(file.AsSpan(16), 1);
        "mdat"u8.CopyTo(file.AsSpan(20));
        BinaryPrimitives.WriteUInt64BigEndian(file.AsSpan(24), size);
        using var s = new MemoryStream(file);
        Assert.Equal(VideoStatus.Broken, Mp4Structure.Status(s));
    }

    [Fact]
    public void Png_named_jpg_is_not_broken()
    {
        var png = new byte[64];
        new byte[] { 0x89, 0x50, 0x4E, 0x47 }.CopyTo(png, 0);
        "IEND"u8.CopyTo(png.AsSpan(56));
        Assert.Null(Problem(png, "jpg"));
    }

    [Fact]
    public void Motion_photo_is_complete_but_a_cut_off_jpeg_is_not()
    {
        var file = new byte[300_000];
        new byte[] { 0xFF, 0xD8, 0xFF, 0xE0 }.CopyTo(file, 0);
        Assert.NotNull(Problem(file, "jpg"));
        new byte[] { 0xFF, 0xD9, 0, 0, 0, 24, (byte)'f', (byte)'t', (byte)'y', (byte)'p' }.CopyTo(file, 65_531);   // across a read boundary
        Assert.Null(Problem(file, "jpg"));
    }
}
