//go:build qualification

package nativeissuer

import (
	"os"
	"path/filepath"
	"strconv"
	"syscall"
	"testing"
	"time"

	"winbot/nativeissuer/internal/jobguard"
)

// This test only accepts the local, independently compiled fixture installed
// by the qualification script. There is no client-supplied launch route.
func TestAuthorityAloneDrainsJob(t *testing.T) {
	exe:=os.Getenv("GUARD_FIXTURE")
	if !filepath.IsAbs(exe) { t.Fatal("run the controlled fixture qualification script") }
	dir:=t.TempDir()
	a,_,l:=fixture(t)
	ticket,err:=a.Begin("agent-a",Agent,l)
	if err!=nil { t.Fatal(err) }
	w,err:=jobguard.Prepare(exe,"worker",dir)
	if err!=nil { t.Fatal(err) }
	if err=a.admitSuspended("agent-a",Agent,l,ticket,w);err!=nil {t.Fatal(err)}
	defer a.StopNow()
	var pid uint64
	for i:=0;i<500;i++ {
		data,e:=os.ReadFile(filepath.Join(dir,"pid"))
		if e==nil {pid,_=strconv.ParseUint(string(data),10,32)}
		if _,e:=os.Stat(filepath.Join(dir,"armed"));e==nil && pid>0 {break}
		time.Sleep(10*time.Millisecond)
	}
	if _,err:=os.Stat(filepath.Join(dir,"armed"));err!=nil || pid==0 {t.Fatal("missing armed descendant")}
	h,err:=syscall.OpenProcess(0x100000,false,uint32(pid))
	if err!=nil {t.Fatal(err)}
	defer syscall.CloseHandle(h)
	if state,e:=syscall.WaitForSingleObject(h,0);e!=nil || state!=258 {t.Fatal("leaf not live")}
	a.StopNow()
	s:=a.Snapshot()
	if !s.StopRequested || s.LeaseActive || s.DrainUnknown || s.WorkerAttached {t.Fatal("stop not verified")}
	if state,e:=syscall.WaitForSingleObject(h,0);e!=nil || state!=0 {t.Fatal("leaf survived issuer STOP")}
	time.Sleep(1150*time.Millisecond)
	if _,e:=os.Stat(filepath.Join(dir,"late"));!os.IsNotExist(e) {t.Fatal("late effect or unknown")}
}
