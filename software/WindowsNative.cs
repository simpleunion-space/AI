using System;
using System.ComponentModel;
using System.Diagnostics;
using Microsoft.Win32.SafeHandles;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

namespace SimpleUnion.Software
{
    public static class WindowsNative
    {
        private const uint CreateSuspended = 0x00000004;
        private const uint CreateNoWindow = 0x08000000;
        private const uint KillOnJobClose = 0x00002000;
        private const int BasicAccountingInformation = 1;
        private const int ExtendedLimitInformation = 9;
        private const uint Infinite = 0xffffffff;
        private const uint WaitTimeout = 258;
        private const int CleanupMilliseconds = 5000;

        public static T AwaitHttpTask<T>(Task<T> task, CancellationToken deadline)
        {
            try
            {
                // Cancel the wait even on streams that ignore a pending read's cancellation token.
                task.Wait(deadline);
                deadline.ThrowIfCancellationRequested();
                return task.GetAwaiter().GetResult();
            }
            catch (AggregateException)
            {
                deadline.ThrowIfCancellationRequested();
                return task.GetAwaiter().GetResult();
            }
            catch (OperationCanceledException)
            {
                task.ContinueWith(completed =>
                {
                    if (completed.IsFaulted) GC.KeepAlive(completed.Exception);
                    if (completed.Status == TaskStatus.RanToCompletion)
                    {
                        IDisposable disposable = (object)completed.Result as IDisposable;
                        if (disposable != null)
                        {
                            try { disposable.Dispose(); }
                            catch (Exception) { } // Preserve the request's original timeout.
                        }
                    }
                }, CancellationToken.None, TaskContinuationOptions.None, TaskScheduler.Default);
                throw;
            }
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct StartupInfo
        {
            public uint Size;
            public string Reserved, Desktop, Title;
            public uint X, Y, XSize, YSize, XCountChars, YCountChars, FillAttribute, Flags;
            public ushort ShowWindow, ReservedSize;
            public IntPtr ReservedPointer, Input, Output, Error;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ProcessInformation
        {
            public IntPtr Process, Thread;
            public uint ProcessId, ThreadId;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct BasicLimitInformation
        {
            public long PerProcessUserTime, PerJobUserTime;
            public uint LimitFlags;
            public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
            public uint ActiveProcessLimit;
            public UIntPtr Affinity;
            public uint PriorityClass, SchedulingClass;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct ExtendedLimits
        {
            public BasicLimitInformation Basic;
            public ulong ReadOps, WriteOps, OtherOps, ReadBytes, WriteBytes, OtherBytes;
            public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemory, PeakJobMemory;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct Accounting
        {
            public long TotalUser, TotalKernel, PeriodUser, PeriodKernel;
            public uint PageFaults, TotalProcesses, ActiveProcesses, TerminatedProcesses;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct FileInformation
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Creation, LastAccess, LastWrite;
            public uint Volume, SizeHigh, SizeLow, Links, IndexHigh, IndexLow;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SystemInformation
        {
            public ushort ProcessorArchitecture, Reserved;
            public uint PageSize;
            public IntPtr MinimumApplicationAddress, MaximumApplicationAddress;
            public UIntPtr ActiveProcessorMask;
            public uint NumberOfProcessors, ProcessorType, AllocationGranularity;
            public ushort ProcessorLevel, ProcessorRevision;
        }

        [DllImport("kernel32.dll")]
        private static extern IntPtr GetCurrentProcess();
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool IsWow64Process2(IntPtr process, out ushort guest, out ushort native);
        [DllImport("kernel32.dll")]
        private static extern void GetNativeSystemInfo(out SystemInformation information);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInformation information);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern IntPtr CreateJobObject(IntPtr attributes, string name);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool CreateProcess(string application, StringBuilder command,
            IntPtr processAttributes, IntPtr threadAttributes, bool inheritHandles, uint flags,
            IntPtr environment, string workingDirectory, ref StartupInfo startup, out ProcessInformation process);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool SetInformationJobObject(IntPtr job, int type, ref ExtendedLimits limits, uint length);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool QueryInformationJobObject(IntPtr job, int type, out Accounting accounting, uint length, out uint written);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint ResumeThread(IntPtr thread);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetExitCodeProcess(IntPtr process, out uint code);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateJobObject(IntPtr job, uint code);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool TerminateProcess(IntPtr process, uint code);
        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern uint WaitForSingleObject(IntPtr handle, uint timeout);
        [DllImport("kernel32.dll")]
        private static extern bool CloseHandle(IntPtr handle);

        public static ushort NativeMachine()
        {
            ushort guest, native;
            try
            {
                if (!IsWow64Process2(GetCurrentProcess(), out guest, out native))
                    throw new Win32Exception();
            }
            catch (EntryPointNotFoundException)
            {
                // Older Windows without IsWow64Process2 predates x86/x64 emulation on Windows ARM64.
                SystemInformation information;
                GetNativeSystemInfo(out information);
                switch (information.ProcessorArchitecture)
                {
                    case 0: return 0x014c; // PROCESSOR_ARCHITECTURE_INTEL
                    case 9: return 0x8664; // PROCESSOR_ARCHITECTURE_AMD64
                    case 12: return 0xaa64; // PROCESSOR_ARCHITECTURE_ARM64
                    default: return 0; // Unsupported architecture.
                }
            }
            return native;
        }

        public static bool IsSameFile(SafeFileHandle first, SafeFileHandle second)
        {
            FileInformation left, right;
            if (!GetFileInformationByHandle(first, out left) || !GetFileInformationByHandle(second, out right))
                throw new Win32Exception();
            return left.Volume == right.Volume && left.IndexHigh == right.IndexHigh && left.IndexLow == right.IndexLow;
        }

        private static uint ActiveProcesses(IntPtr job)
        {
            Accounting accounting;
            uint written;
            if (!QueryInformationJobObject(job, BasicAccountingInformation, out accounting,
                (uint)Marshal.SizeOf(typeof(Accounting)), out written))
                throw new Win32Exception();
            return accounting.ActiveProcesses;
        }

        private static void WaitForProcess(IntPtr process, uint timeout)
        {
            uint result = WaitForSingleObject(process, timeout);
            if (result == WaitTimeout) throw new TimeoutException("The installer process did not exit within the wait limit.");
            if (result != 0) throw new Win32Exception();
        }

        private static void StopJobAndWait(IntPtr job, IntPtr process)
        {
            Stopwatch timer = Stopwatch.StartNew();
            if (ActiveProcesses(job) != 0 && !TerminateJobObject(job, 1)) throw new Win32Exception();
            while (ActiveProcesses(job) != 0)
            {
                if (timer.ElapsedMilliseconds >= CleanupMilliseconds)
                    throw new TimeoutException("The installer job still has active processes after the cleanup deadline.");
                Thread.Sleep(25);
            }
            WaitForProcess(process, (uint)Math.Max(0, CleanupMilliseconds - timer.ElapsedMilliseconds));
        }

        public static int RunJob(string file, string arguments, string directory, int timeoutMilliseconds)
        {
            IntPtr job = CreateJobObject(IntPtr.Zero, null);
            if (job == IntPtr.Zero) throw new Win32Exception();
            ProcessInformation process = new ProcessInformation();
            bool assigned = false, finished = false;
            Exception failure = null;
            try
            {
                ExtendedLimits limits = new ExtendedLimits();
                limits.Basic.LimitFlags = KillOnJobClose;
                if (!SetInformationJobObject(job, ExtendedLimitInformation, ref limits,
                    (uint)Marshal.SizeOf(typeof(ExtendedLimits))))
                    throw new Win32Exception();

                StartupInfo startup = new StartupInfo();
                startup.Size = (uint)Marshal.SizeOf(typeof(StartupInfo));
                startup.Flags = 1; // STARTF_USESHOWWINDOW with SW_HIDE.
                StringBuilder command = new StringBuilder("\"" + file + "\" " + arguments);
                if (!CreateProcess(file, command, IntPtr.Zero, IntPtr.Zero, false,
                    CreateSuspended | CreateNoWindow, IntPtr.Zero, directory, ref startup, out process))
                    throw new Win32Exception();
                if (!AssignProcessToJobObject(job, process.Process))
                    throw new Win32Exception();
                assigned = true;

                // The installer cannot create descendants before it joins this job.
                Stopwatch timer = Stopwatch.StartNew();
                if (ResumeThread(process.Thread) == Infinite)
                    throw new Win32Exception();
                while (ActiveProcesses(job) != 0)
                {
                    if (timer.ElapsedMilliseconds >= timeoutMilliseconds)
                        throw new TimeoutException("The installer job exceeded its time limit.");
                    Thread.Sleep(25);
                }
                WaitForProcess(process.Process, (uint)Math.Max(0, timeoutMilliseconds - timer.ElapsedMilliseconds));
                finished = true;
                uint code;
                if (!GetExitCodeProcess(process.Process, out code))
                    throw new Win32Exception();
                return unchecked((int)code);
            }
            catch (Exception problem)
            {
                failure = problem;
                throw;
            }
            finally
            {
                try
                {
                    if (assigned && !finished) StopJobAndWait(job, process.Process);
                    else if (!assigned && process.Process != IntPtr.Zero)
                    {
                        // This process is still suspended and belongs to this invocation.
                        if (!TerminateProcess(process.Process, 1)) throw new Win32Exception();
                        WaitForProcess(process.Process, CleanupMilliseconds);
                    }
                }
                catch (Exception cleanup)
                {
                    if (failure == null) throw;
                    failure.Data["SoftwareInstallerCleanupError"] = cleanup.Message;
                }
                finally
                {
                    if (process.Thread != IntPtr.Zero) CloseHandle(process.Thread);
                    if (process.Process != IntPtr.Zero) CloseHandle(process.Process);
                    CloseHandle(job);
                }
            }
        }
    }
}
