using System;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Threading;
using Microsoft.Win32.SafeHandles;

// Parsec VDD protocol reference: https://github.com/nomi-san/parsec-vdd/blob/main/core/parsec-vdd.h
public sealed class ParsecVirtualDisplay : IDisposable
{
    public const string MonitorId = "PSCCDD0";
    private static readonly Guid InterfaceId = new Guid("00b41627-04c4-429e-a26e-0265cf50c8fa");
    private const uint AddDisplay = 0x0022e004;
    private const uint RemoveDisplay = 0x0022a008;
    private const uint KeepAlive = 0x0022a00c;
    private const uint ReadWrite = 0xc0000000;
    private const uint ShareReadWrite = 3;
    private const uint OpenExisting = 3;
    private const uint BufferTooSmall = 0x1a;
    private const int InvalidHandle = 6;
    private const int DeviceNotConnected = 1167;

    [DllImport("cfgmgr32.dll", ExactSpelling = true)]
    private static extern uint CM_Get_Device_Interface_List_SizeW(out uint length, ref Guid interfaceId,
        IntPtr instance, uint flags);

    [DllImport("cfgmgr32.dll", ExactSpelling = true, CharSet = CharSet.Unicode)]
    private static extern uint CM_Get_Device_Interface_ListW(ref Guid interfaceId, IntPtr instance,
        [Out] char[] paths, uint length, uint flags);

    [DllImport("kernel32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    private static extern SafeFileHandle CreateFileW(string path, uint access, uint share, IntPtr security,
        uint creation, uint flags, IntPtr template);

    [DllImport("kernel32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool DeviceIoControl(SafeFileHandle device, uint code, byte[] input, uint inputLength,
        out uint output, uint outputLength, out uint written, IntPtr overlapped);

    private readonly object gate = new object();
    private readonly SafeFileHandle device;
    private readonly byte[] keepAliveBuffer = new byte[32];
    private readonly Timer timer;
    private readonly int index;
    private bool closed;
    private int keepAliveError;

    public ParsecVirtualDisplay()
    {
        device = OpenDevice();
        index = -1;
        try
        {
            uint created = Send(AddDisplay, keepAliveBuffer);
            if (created > 15) throw new InvalidOperationException("Parsec VDD returned an invalid display index.");
            index = (int)created;
            Send(KeepAlive, keepAliveBuffer);
            timer = new Timer(Ping, null, 50, 50);
        }
        catch
        {
            Dispose();
            throw;
        }
    }

    public static void CheckAccess()
    {
        using (OpenDevice()) { }
    }

    private static SafeFileHandle OpenDevice()
    {
        var interfaceId = InterfaceId;
        for (int attempt = 0; attempt < 3; attempt++)
        {
            uint length;
            uint result = CM_Get_Device_Interface_List_SizeW(out length, ref interfaceId, IntPtr.Zero, 0);
            if (result != 0) throw new InvalidOperationException("Could not enumerate Parsec VDD: " + result);
            var locations = new char[length];
            result = CM_Get_Device_Interface_ListW(ref interfaceId, IntPtr.Zero, locations, length, 0);
            if (result == BufferTooSmall) continue;
            if (result != 0) throw new InvalidOperationException("Could not locate Parsec VDD: " + result);
            var paths = new string(locations).Split(new[] { '\0' }, StringSplitOptions.RemoveEmptyEntries);
            if (paths.Length != 1) throw new InvalidOperationException("Expected one available Parsec VDD interface.");
            var handle = CreateFileW(paths[0], ReadWrite, ShareReadWrite, IntPtr.Zero, OpenExisting, 0, IntPtr.Zero);
            if (!handle.IsInvalid) return handle;
            int error = Marshal.GetLastWin32Error();
            handle.Dispose();
            throw new Win32Exception(error);
        }
        throw new InvalidOperationException("The Parsec VDD interface list kept changing.");
    }

    private uint Send(uint command, byte[] buffer)
    {
        uint result;
        uint bytes;
        if (!DeviceIoControl(device, command, buffer, (uint)buffer.Length, out result, 4, out bytes, IntPtr.Zero))
            throw new Win32Exception(Marshal.GetLastWin32Error());
        if (command == AddDisplay && bytes < 4)
            throw new InvalidOperationException("The virtual display index was missing.");
        return result;
    }

    private void Ping(object unused)
    {
        lock (gate)
        {
            if (closed) return;
            uint output;
            uint bytes;
            if (!DeviceIoControl(device, KeepAlive, keepAliveBuffer, (uint)keepAliveBuffer.Length,
                out output, 4, out bytes, IntPtr.Zero))
            {
                int error = Marshal.GetLastWin32Error();
                keepAliveError = error != 0 ? error : 1;
            }
        }
    }

    public void CheckHealth()
    {
        lock (gate)
        {
            if (keepAliveError != 0) throw new Win32Exception(keepAliveError);
        }
    }

    public void Dispose()
    {
        lock (gate)
        {
            if (closed) return;
            closed = true;
            if (timer != null) timer.Dispose();
            try
            {
                if (index >= 0)
                {
                    var buffer = new byte[32];
                    buffer[0] = (byte)(index >> 8);
                    buffer[1] = (byte)index;
                    try { Send(RemoveDisplay, buffer); }
                    catch (Win32Exception error)
                    {
                        if (error.NativeErrorCode != InvalidHandle && error.NativeErrorCode != DeviceNotConnected)
                            throw;
                        // Windows can retire the driver handle as the physical topology returns.
                    }
                }
            }
            finally
            {
                device.Dispose();
            }
        }
    }
}
