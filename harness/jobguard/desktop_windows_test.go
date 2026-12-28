//go:build qualification

package jobguard

import (
    "encoding/json"
    "os"
    "path/filepath"
    "strings"
    "syscall"
    "testing"
    "time"
    "unsafe"
)

func TestDesktop(t *testing.T) {
    for _,mode:=range []string{"save","interrupt"} {
        t.Run(mode,func(t *testing.T){
            dir:=t.TempDir()
            receipt:=filepath.Join(dir,"receipt")
            exe:=filepath.Join(os.Getenv("SystemRoot"),"System32","WindowsPowerShell","v1.0","powershell.exe")
            script,e:=filepath.Abs("../roundtrip.ps1")
            if e!=nil {t.Fatal(e)}
            args:=[]string{"-STA","-NoProfile","-File",script,"-Receipt",receipt}
            if mode=="interrupt" {args=append(args,"-HoldOpen")}
            w,e:=Prepare(exe,args...)
            if e!=nil {t.Fatal(e)}
            defer w.Stop()
            if e=w.Resume();e!=nil {t.Fatal(e)}
            if mode=="save" {
                if state,err:=syscall.WaitForSingleObject(w.pi.Process,25000);err!=nil || state!=0 {t.Fatal("form timeout")}
                var code uint32
                if err:=syscall.GetExitCodeProcess(w.pi.Process,&code);err!=nil || code!=0 {t.Fatal("form error",code)}
                var r struct {Verified int; Clean,Stopped bool; Verdict,Commit string}
                data,err:=os.ReadFile(receipt)
                if err!=nil || json.Unmarshal(data,&r)!=nil || r.Verified!=3 || !r.Clean || !r.Stopped || r.Verdict!="PASS" || r.Commit!=os.Getenv("GITHUB_SHA") {t.Fatal("invalid receipt")}
            } else {
                folder:=waitFile(t,dir,"receipt")
                base:=filepath.Base(folder)
                if !strings.EqualFold(filepath.Dir(folder),filepath.Clean(os.Getenv("RUNNER_TEMP"))) || len(base)!=36 {t.Fatal("unknown temp location")}
                for _,c:=range base {if !strings.ContainsRune("abcdef0123456789-",c) {t.Fatal("invalid scratch name")}}
                t.Cleanup(func(){if err:=os.RemoveAll(folder);err!=nil {t.Error(err)}})
                child:=pin(t,folder,"ready")
                var member uint32
                ok,_,_:=inJob.Call(uintptr(child),uintptr(w.job),uintptr(unsafe.Pointer(&member)))
                if ok==0 || member!=1 {t.Fatal("form not in job")}
                path:=filepath.Join(folder,"result.txt")
                before,err:=os.ReadFile(path)
                if err!=nil || !strings.HasPrefix(string(before),"ไทย-") {t.Fatal("missing saved outcome")}
                if err:=w.Stop();err!=nil {t.Fatal(err)}
                if state,err:=syscall.WaitForSingleObject(child,0);err!=nil || state!=0 {t.Fatal("form survived")}
                time.Sleep(500*time.Millisecond)
                after,err:=os.ReadFile(path)
                if err!=nil || string(before)!=string(after) {t.Fatal("late mutation")}
            }
            if err:=w.Stop();err!=nil {t.Fatal(err)}
        })
    }
}
