using System;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;

public static class DisplayTopology
{
    private const uint AllPaths = 1;
    private const uint ActivePaths = 2;
    private const uint PathActive = 1;
    private const uint Validate = 0x40;
    private const uint Apply = 0x80;
    private const uint UseDatabase = 0xf;
    private const uint UseSupplied = 0x20;
    private const uint AllowChanges = 0x400;
    private const uint NoMode = uint.MaxValue;
    private const int InsufficientBuffer = 122;
    private const uint DesktopReadObjects = 0x0001;
    private const int UserObjectName = 2;

    [StructLayout(LayoutKind.Sequential)]
    private struct AdapterId { public uint Low; public int High; }

    [StructLayout(LayoutKind.Sequential)]
    private struct Source
    {
        public AdapterId Adapter;
        public uint Id, ModeIndex, Status;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Target
    {
        public AdapterId Adapter;
        public uint Id, ModeIndex, Technology, Rotation, Scaling;
        public uint RefreshNumerator, RefreshDenominator, ScanLine, Available, Status;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct Path
    {
        public Source Source;
        public Target Target;
        public uint Flags;
    }

    [StructLayout(LayoutKind.Explicit, Size = 64)]
    private struct Mode
    {
        [FieldOffset(0)] public uint Type;
        [FieldOffset(4)] public uint Id;
        [FieldOffset(8)] public AdapterId Adapter;
        // The remaining 48 bytes hold the Win32 source/target mode union.
        [FieldOffset(16)] public ulong ModeData0;
        [FieldOffset(24)] public ulong ModeData1;
        [FieldOffset(32)] public ulong ModeData2;
        [FieldOffset(40)] public ulong ModeData3;
        [FieldOffset(48)] public ulong ModeData4;
        [FieldOffset(56)] public ulong ModeData5;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct TargetName
    {
        public uint Type, Size;
        public AdapterId Adapter;
        public uint Id, Flags, Technology;
        public ushort Manufacturer, Product;
        public uint Connector;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string FriendlyName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DevicePath;
    }

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int GetDisplayConfigBufferSizes(uint flags, out uint paths, out uint modes);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int QueryDisplayConfig(uint flags, ref uint paths, [Out] Path[] pathData,
        ref uint modes, [Out] Mode[] modeData, IntPtr topology);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int SetDisplayConfig(uint paths, Path[] pathData, uint modes, Mode[] modeData, uint flags);

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern int DisplayConfigGetDeviceInfo(ref TargetName packet);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool LockWorkStation();

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    private static extern IntPtr OpenInputDesktop(uint flags, [MarshalAs(UnmanagedType.Bool)] bool inherit, uint desiredAccess);

    [DllImport("user32.dll", ExactSpelling = true, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool CloseDesktop(IntPtr desktop);

    [DllImport("user32.dll", ExactSpelling = true, CharSet = CharSet.Unicode, SetLastError = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool GetUserObjectInformationW(IntPtr obj, int index, StringBuilder info, int length, out int needed);

    private sealed class QueryResult
    {
        public Path[] Paths;
        public Mode[] Modes;
    }

    public static void LockScreen()
    {
        if (!LockWorkStation())
            throw new Win32Exception(Marshal.GetLastWin32Error(), "Lock workstation");
    }

    public static bool IsSessionLocked()
    {
        IntPtr desktop = OpenInputDesktop(0, false, DesktopReadObjects);
        if (desktop == IntPtr.Zero)
            return true;
        try
        {
            var name = new StringBuilder(64);
            int needed;
            if (!GetUserObjectInformationW(desktop, UserObjectName, name, name.Capacity * sizeof(char), out needed))
                return false;
            return !string.Equals(name.ToString(), "Default", StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            CloseDesktop(desktop);
        }
    }

    private static void Check(int status, string operation)
    {
        if (status != 0)
            throw new Win32Exception(status, operation + ": " + new Win32Exception(status).Message);
    }

    private static QueryResult Query(uint flags)
    {
        for (int attempt = 0; attempt < 4; attempt++)
        {
            uint pathCount;
            uint modeCount;
            Check(GetDisplayConfigBufferSizes(flags, out pathCount, out modeCount), "Size display topology");
            var paths = new Path[pathCount];
            var modes = new Mode[modeCount];
            int status = QueryDisplayConfig(flags, ref pathCount, paths, ref modeCount, modes, IntPtr.Zero);
            if (status == InsufficientBuffer) continue;
            Check(status, "Read display topology");
            Array.Resize(ref paths, (int)pathCount);
            Array.Resize(ref modes, (int)modeCount);
            return new QueryResult { Paths = paths, Modes = modes };
        }
        throw new InvalidOperationException("The Windows display topology is changing.");
    }

    private static string DevicePath(Path path)
    {
        var name = new TargetName
        {
            Type = 2,
            Size = (uint)Marshal.SizeOf(typeof(TargetName)),
            Adapter = path.Target.Adapter,
            Id = path.Target.Id
        };
        return DisplayConfigGetDeviceInfo(ref name) == 0 ? name.DevicePath ?? "" : "";
    }

    private static string MonitorId(string devicePath)
    {
        var parts = devicePath.Split('#');
        return parts.Length > 1 ? parts[1] : "";
    }

    private static string[] Ids(Path[] paths)
    {
        return paths.Select(DevicePath)
            .OrderBy(id => id, StringComparer.OrdinalIgnoreCase).ToArray();
    }

    public static string[] ActiveMonitors()
    {
        return Ids(Query(ActivePaths).Paths);
    }

    public static string[] AvailableMonitors()
    {
        return Query(AllPaths).Paths
            .Where(path => path.Target.Available != 0)
            .Select(path => MonitorId(DevicePath(path))).Where(id => id.Length != 0)
            .Distinct(StringComparer.OrdinalIgnoreCase).ToArray();
    }

    public static void Save(string file)
    {
        var current = Query(ActivePaths);
        var ids = Ids(current.Paths);
        if (ids.Length == 0 || ids.Any(string.IsNullOrEmpty))
            throw new InvalidOperationException("The current display layout could not be identified.");
        using (var writer = new BinaryWriter(File.Create(file)))
        {
            writer.Write(ids.Length);
            foreach (string id in ids) writer.Write(id);
            WriteArray(writer, current.Paths);
            WriteArray(writer, current.Modes);
        }
    }

    public static string Only(string monitorId)
    {
        var candidates = Query(AllPaths).Paths
            .Where(path => path.Target.Available != 0)
            .Select(path => new { Path = path, Device = DevicePath(path) })
            .Where(candidate => string.Equals(MonitorId(candidate.Device), monitorId, StringComparison.OrdinalIgnoreCase))
            .ToArray();
        if (candidates.Select(candidate => candidate.Device).Distinct(StringComparer.OrdinalIgnoreCase).Count() != 1)
            throw new InvalidOperationException("Expected one identifiable target for " + monitorId + ".");

        int lastError = 1168;
        foreach (var candidate in candidates)
        {
            var path = candidate.Path;
            path.Flags = PathActive;
            path.Source.ModeIndex = NoMode;
            path.Target.ModeIndex = NoMode;
            var selection = new[] { path };
            lastError = SetDisplayConfig(1, selection, 0, null, Validate | UseSupplied | AllowChanges);
            if (lastError != 0) continue;
            Check(SetDisplayConfig(1, selection, 0, null, Apply | UseSupplied | AllowChanges), "Enable only " + monitorId);
            return candidate.Device;
        }
        throw new Win32Exception(lastError, "Could not validate the display path for " + monitorId + ".");
    }

    public static string[] Restore(string file, bool allowChanges = false, bool useDatabase = false)
    {
        using (var reader = new BinaryReader(File.OpenRead(file)))
        {
            int count = reader.ReadInt32();
            if (count < 1 || count > 64) throw new InvalidDataException("Invalid display snapshot.");
            var ids = new string[count];
            for (int i = 0; i < ids.Length; i++) ids[i] = reader.ReadString();
            var paths = ReadArray<Path>(reader);
            var modes = ReadArray<Mode>(reader);
            if (paths.Length != count) throw new InvalidDataException("Invalid display snapshot.");
            if (useDatabase)
            {
                Check(SetDisplayConfig(0, null, 0, null, Apply | UseDatabase), "Restore Windows' saved layout");
            }
            else
            {
                uint flags = Apply | UseSupplied | (allowChanges ? AllowChanges : 0);
                Check(SetDisplayConfig((uint)paths.Length, paths, (uint)modes.Length, modes, flags),
                    "Restore saved display paths and modes");
            }
            return ids;
        }
    }

    private static void WriteArray<T>(BinaryWriter writer, T[] array) where T : struct
    {
        writer.Write(array.Length);
        if (array.Length == 0) return;
        int length = array.Length * Marshal.SizeOf(typeof(T));
        byte[] bytes = new byte[length];
        GCHandle handle = GCHandle.Alloc(array, GCHandleType.Pinned);
        try
        {
            Marshal.Copy(handle.AddrOfPinnedObject(), bytes, 0, length);
        }
        finally
        {
            handle.Free();
        }
        writer.Write(bytes);
    }

    private static T[] ReadArray<T>(BinaryReader reader) where T : struct
    {
        int count = reader.ReadInt32();
        if (count < 0 || count > 1024) throw new InvalidDataException("Invalid display snapshot.");
        T[] result = new T[count];
        if (count == 0) return result;
        int length = count * Marshal.SizeOf(typeof(T));
        byte[] bytes = reader.ReadBytes(length);
        if (bytes.Length != length) throw new EndOfStreamException();
        GCHandle handle = GCHandle.Alloc(result, GCHandleType.Pinned);
        try
        {
            Marshal.Copy(bytes, 0, handle.AddrOfPinnedObject(), length);
        }
        finally
        {
            handle.Free();
        }
        return result;
    }
}
