using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Threading;
using System.IO;
using System.Text;
public static class LifecycleProbe {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
    struct Startup {
        public int size;
        public IntPtr reserved, desktop, title;
        public int x,y,w,h,cols,rows,fill,flags;
        public short show, bytes;
        public IntPtr data, input, output, error, attrs;
    }
    [StructLayout(LayoutKind.Sequential)]
    struct ProcessInfo {public IntPtr process, thread; public int pid,tid;}
    [DllImport("kernel32.dll",CharSet=CharSet.Unicode,SetLastError=true)]
    static extern bool CreateProcess(string app,StringBuilder cmd,IntPtr p,IntPtr t,bool inherit,uint flags,IntPtr env,string cwd,ref Startup si,out ProcessInfo pi);
    [DllImport("kernel32.dll",SetLastError=true)] static extern IntPtr CreateJobObject(IntPtr attr,string name);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool InitializeProcThreadAttributeList(IntPtr list,int count,int flags,ref IntPtr size);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool UpdateProcThreadAttribute(IntPtr list,int flags,IntPtr key,IntPtr value,IntPtr length,IntPtr old,IntPtr size);
    [DllImport("kernel32.dll")] static extern void DeleteProcThreadAttributeList(IntPtr list);
    static bool Launch(IntPtr job,string exe,string dir,out ProcessInfo pi) {
        Startup si=new Startup();
        si.size=Marshal.SizeOf(si);
        IntPtr size=IntPtr.Zero;
        InitializeProcThreadAttributeList(IntPtr.Zero,1,0,ref size);
        Check(size.ToInt64()>0,"attribute size");
        si.attrs=Marshal.AllocHGlobal(size);
        IntPtr value=Marshal.AllocHGlobal(IntPtr.Size);
        bool ready=false;
        try {
            ready=InitializeProcThreadAttributeList(si.attrs,1,0,ref size);
            Check(ready,"attribute init");
            Marshal.WriteIntPtr(value,job);
            Check(UpdateProcThreadAttribute(si.attrs,0,new IntPtr(0x2000D),value,new IntPtr(IntPtr.Size),IntPtr.Zero,IntPtr.Zero),"job list");
            return CreateProcess(exe,new StringBuilder(Quote(exe)+" worker "+Quote(dir)),IntPtr.Zero,IntPtr.Zero,false,0x08080004,IntPtr.Zero,dir,ref si,out pi);
        } finally {
            if(ready) DeleteProcThreadAttributeList(si.attrs);
            Marshal.FreeHGlobal(value);
            Marshal.FreeHGlobal(si.attrs);
        }
    }
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool IsProcessInJob(IntPtr process,IntPtr job,out bool member);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool QueryInformationJobObject(IntPtr job,int kind,IntPtr buffer,int size,IntPtr returned);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool SetInformationJobObject(IntPtr job,int kind,IntPtr buffer,int size);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool TerminateJobObject(IntPtr job,uint status);
    [DllImport("kernel32.dll",SetLastError=true)] static extern bool TerminateProcess(IntPtr process,uint status);
    [DllImport("kernel32.dll")] static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")] static extern uint WaitForSingleObject(IntPtr handle,uint ms);
    [DllImport("kernel32.dll")] static extern bool CloseHandle(IntPtr handle);
    static void Check(bool ok,string stage) {
        if(!ok) throw new Exception(stage+" failed, last Win32 error "+Marshal.GetLastWin32Error());
    }
    static int Count(IntPtr job,IntPtr buf) {
        Check(QueryInformationJobObject(job,1,buf,48,IntPtr.Zero),"accounting");
        return Marshal.ReadInt32(buf,40);
    }
    static void Member(IntPtr handle,IntPtr job) {
        bool member;
        Check(IsProcessInJob(handle,job,out member) && member && WaitForSingleObject(handle,0)==258,"live member");
    }
    static string Quote(string s) {return "\""+s+"\"";}
    public static int Main(string[] args) {
        if(args.Length==2 && args[0]=="leaf") {
            File.WriteAllText(Path.Combine(args[1],"armed"),"armed");
            Thread.Sleep(1000);
            File.WriteAllText(Path.Combine(args[1],"late"),"late");
            return 0;
        }
        string exe=Process.GetCurrentProcess().MainModule.FileName;
        if(args.Length==2 && args[0]=="worker") {
            File.WriteAllText(Path.Combine(args[1],"started"),"started");
            using(Process leaf=Process.Start(new ProcessStartInfo(exe,"leaf "+Quote(args[1])) { UseShellExecute=false, CreateNoWindow=true })) {
                File.WriteAllText(Path.Combine(args[1],"pid"),leaf.Id.ToString());
                leaf.WaitForExit(10000);
            }
            return 0;
        }
        if(args.Length!=0 || IntPtr.Size!=8) return 2;
        for(int i=0;i<3;i++) {
            Exercise(false);
            Exercise(true);
        }
        Console.WriteLine("OWNED_JOB_OK beforeResume=3 activeTree=3 invalidRejected=6 atomic=true");
        return 0;
    }
    static void Exercise(bool run) {
        string dir=Directory.CreateDirectory(Path.Combine(Path.GetTempPath(),Guid.NewGuid().ToString("N"))).FullName;
        IntPtr job=CreateJobObject(IntPtr.Zero,null);
        IntPtr buf=Marshal.AllocHGlobal(144);
        ProcessInfo pi=new ProcessInfo();
        Process leaf=null;
        bool assigned=false;
        try {
            Check(job!=IntPtr.Zero,"create");
            Marshal.Copy(new byte[144],0,buf,144);
            Marshal.WriteInt32(buf,16,0x2000);
            Check(SetInformationJobObject(job,9,buf,144),"kill on close");
            string exe=Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"FormWorker.exe");
            Check(!Launch(new IntPtr(0x12345678),exe,dir,out pi),"invalid job admitted");
            Check(pi.process==IntPtr.Zero && Directory.GetFiles(dir).Length==0,"invalid job residue");
            Check(Launch(job,exe,dir,out pi),"atomic suspended launch");
            assigned=true;
            Member(pi.process,job);
            Check(Count(job,buf)==1 && Directory.GetFiles(dir).Length==0,"barrier");
            if(run) {
                Check(ResumeThread(pi.thread)==1,"resume");
                string path=Path.Combine(dir,"pid");
                int pid=0;
                for(int n=0;n<200;n++) {
                    try {if(int.TryParse(File.ReadAllText(path),out pid)) break;} catch(IOException){}
                    Thread.Sleep(20);
                }
                Check(pid>0,"descendant readiness");
                leaf=Process.GetProcessById(pid);
                Member(leaf.Handle,job);
                for(int i=0;i<200 && !File.Exists(Path.Combine(dir,"armed"));i++) Thread.Sleep(20);
                Check(File.Exists(Path.Combine(dir,"armed")),"armed");
                int active=Count(job,buf);
                if(active!=2 && QueryInformationJobObject(job,3,buf,144,IntPtr.Zero)) {
                    for(int i=0;i<Math.Min(16,Marshal.ReadInt32(buf,4));i++) {
                        using(var member=Process.GetProcessById((int)Marshal.ReadInt64(buf,8+8*i))) {
                            Console.WriteLine("job member="+member.ProcessName);
                        }
                    }
                }
                Check(active==2,"active tree count="+active);
            }
            Stopwatch sw=Stopwatch.StartNew();
            Check(TerminateJobObject(job,1),"stop");
            Check(WaitForSingleObject(pi.process,3000)==0,"worker exit");
            if(run) Check(WaitForSingleObject(leaf.Handle,3000)==0,"leaf exit");
            while(Count(job,buf)!=0 && sw.ElapsedMilliseconds<3000) Thread.Sleep(10);
            Check(Count(job,buf)==0 && sw.ElapsedMilliseconds<3000,"drain deadline");
            Thread.Sleep(run ? 1200 : 150);
            Check(File.Exists(Path.Combine(dir,"started"))==run && !File.Exists(Path.Combine(dir,"late")),"effect");
            Console.WriteLine("mode={0} active=0 stopMsWithObservation={1}",run?"tree":"beforeResume",sw.ElapsedMilliseconds);
        } finally {
            if(!assigned && pi.process!=IntPtr.Zero) TerminateProcess(pi.process,1);
            if(job!=IntPtr.Zero) CloseHandle(job);
            if(pi.thread!=IntPtr.Zero) CloseHandle(pi.thread);
            if(pi.process!=IntPtr.Zero) {WaitForSingleObject(pi.process,3000); CloseHandle(pi.process);}
            if(leaf!=null) leaf.Dispose();
            Marshal.FreeHGlobal(buf);
            Directory.Delete(dir,true);
        }
    }
}
