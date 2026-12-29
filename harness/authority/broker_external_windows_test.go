//go:build qualification && windows

// External acceptance uses only exported entry points and independent OS
// observations. No private broker fields or test-only grant constructors.
package nativeissuer_test

import (
 "bytes"
 "context"
 "crypto/ed25519"
 "crypto/rand"
 "crypto/sha256"
 "encoding/binary"
 "errors"
 "fmt"
 "os"
 "path/filepath"
 "strconv"
 "syscall"
 "testing"
 "time"
 "unsafe"

 api "winbot/nativeissuer"
 "winbot/nativeissuer/internal/jobguard"
)

func TestExternalBrokerAcceptance(t *testing.T) {
 dir:=t.TempDir()
 history:=filepath.Join(dir,"reservations")
 if e:=os.WriteFile(history,nil,0600);e!=nil {t.Fatal(e)}
 exe:=os.Getenv("GUARD_FIXTURE")
 if !filepath.IsAbs(exe){t.Fatal("missing fixture")}
 ptr,e:=syscall.UTF16PtrFromString(exe)
 if e!=nil {t.Fatal(e)}
 file,e:=syscall.CreateFile(ptr,syscall.GENERIC_READ,syscall.FILE_SHARE_READ,nil,syscall.OPEN_EXISTING,syscall.FILE_ATTRIBUTE_NORMAL,0)
 if e!=nil {t.Fatal(e)}
 defer syscall.CloseHandle(file)
 measure:=func()[32]byte{
  data,err:=os.ReadFile(exe)
  if err!=nil {t.Fatal(err)}
  return sha256.Sum256(append([]byte("disposable/1\x00"+exe+"\x00worker\x00"+dir+"\x00"),data...))
 }
 sessionOf:=func(pid uint32)uint32{
  var id uint32
  ok,_,_:=syscall.NewLazyDLL("kernel32.dll").NewProc("ProcessIdToSessionId").Call(uintptr(pid),uintptr(unsafe.Pointer(&id)))
  if ok==0 || id==0 || id==^uint32(0) {t.Fatal("invalid observed session")}
  return id
 }
 sid:=sessionOf(uint32(os.Getpid()))
 token,e:=syscall.OpenCurrentProcessToken()
 if e!=nil {t.Fatal(e)}
 defer token.Close()
 var stats [16]uint64
 var size uint32
 if syscall.GetTokenInformation(token,syscall.TokenStatistics,(*byte)(unsafe.Pointer(&stats)),uint32(unsafe.Sizeof(stats)),&size)!=nil || size<16 || stats[1]==0 {t.Fatal("missing logon witness")}
 owner,signer,e:=ed25519.GenerateKey(rand.Reader)
 if e!=nil {t.Fatal(e)}
 actor,caller,e:=ed25519.GenerateKey(rand.Reader)
 if e!=nil {t.Fatal(e)}
 scope:=api.BrokerScope{Session:sid,Kind:api.Agent,Caller:[32]byte(actor)}
 if _,e=rand.Read(scope.Operation[:]);e!=nil {t.Fatal(e)}
 digest:=measure()
 b,e:=api.OpenBroker(context.Background(),history,[32]byte(owner),scope,digest,func()(*jobguard.Worker,[32]byte,error){
  d:=measure()
  w,err:=jobguard.Prepare(exe,"worker",dir)
  return w,d,err
 })
 if e!=nil {t.Fatal(e)}
 defer b.Close()
 // Reconstruct the expected operation from independently observed attributes.
 h:=sha256.New()
 h.Write([]byte("broker/local/1\x00"))
 if e=binary.Write(h,binary.BigEndian,sid);e!=nil {t.Fatal(e)}
 h.Write(digest[:])
 fmt.Fprintf(h,"%016x",stats[1])
 outer:=sha256.New()
 outer.Write([]byte("reserved-workload/1\x00"))
 outer.Write(scope.Operation[:])
 outer.Write(h.Sum(nil))
 expected:=outer.Sum(nil)
 const action="run-enrolled"
 start:=time.Now()
 a,c,e:=b.Challenge(action,scope,30*time.Second)
 if e!=nil {t.Fatal(e)}
 prefix:=[]byte("local-workload/1\x00")
 check:=func(msg []byte,role byte){
  if len(msg)!=len(prefix)+114 || !bytes.HasPrefix(msg,prefix){t.Fatal("unexpected message")}
  body:=msg[len(prefix):]
  expiry:=time.Unix(0,int64(binary.BigEndian.Uint64(body[10:18])))
  if body[0]!=role || body[1]!=byte(api.Agent) || binary.BigEndian.Uint64(body[2:10])==0 ||
   !expiry.After(start) || expiry.After(time.Now().Add(30*time.Second)) ||
   bytes.Equal(body[18:50],make([]byte,32)) || !bytes.Equal(body[50:82],expected) ||
   !bytes.Equal(body[82:],actor) {t.Fatal("signing scope mismatch")}
 }
 check(a,1)
 check(c,2)
 if !bytes.Equal(a[len(prefix)+1:],c[len(prefix)+1:]) {t.Fatal("inconsistent intents")}
 first,second:=ed25519.Sign(signer,a),ed25519.Sign(caller,c)
 if !errors.Is(b.Dispatch("other",scope,first,second),api.ErrDenied) {t.Fatal("alternate accepted")}
 for _,name:=range []string{"started","armed","pid"}{
  if _,err:=os.Stat(filepath.Join(dir,name));!os.IsNotExist(err){t.Fatal("effect before grant")}
 }
 if e=b.Dispatch(action,scope,first,second);e!=nil {t.Fatal(e)}
 var pid uint64
 deadline:=time.Now().Add(4*time.Second)
 for time.Now().Before(deadline){
  raw,_:=os.ReadFile(filepath.Join(dir,"pid"))
  armed,_:=os.ReadFile(filepath.Join(dir,"armed"))
  pid,e=strconv.ParseUint(string(raw),10,32)
  if e==nil && pid!=0 && string(armed)=="armed" {break}
  pid=0
  time.Sleep(10*time.Millisecond)
 }
 if pid==0 || sessionOf(uint32(pid))!=sid {t.Fatal("wrong descendant")}
 process,e:=syscall.OpenProcess(0x101000,false,uint32(pid))
 if e!=nil {t.Fatal(e)}
 defer syscall.CloseHandle(process)
 if state,err:=syscall.WaitForSingleObject(process,0);err!=nil || state!=258 {t.Fatal("not live")}
 if e=b.Stop();e!=nil {t.Fatal(e)}
 if state,err:=syscall.WaitForSingleObject(process,0);err!=nil || state!=0 {t.Fatal("descendant not drained")}
 if !errors.Is(b.Dispatch(action,scope,first,second),api.ErrDenied) {t.Fatal("stale authorization")}
 if e=b.Close();e!=nil {t.Fatal(e)}
 time.Sleep(1100*time.Millisecond)
 if _,err:=os.Stat(filepath.Join(dir,"late"));!os.IsNotExist(err){t.Fatal("late effect")}
 t.Log("external witness verified signed scope, session, alternate denial, live descendant and stop")
}
