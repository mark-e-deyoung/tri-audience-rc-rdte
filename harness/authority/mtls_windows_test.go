//go:build qualification && mtls

package nativeissuer

import (
 "crypto/sha256"
 "crypto/tls"
 "crypto/x509"
 "encoding/binary"
 "encoding/json"
 "fmt"
 "net"
 "os"
 "os/exec"
 "path/filepath"
 "strconv"
 "testing"
 "time"

 "winbot/nativeissuer/internal/jobguard"
)

func TestSignedMTLSPilot(t *testing.T) { verifyMTLSPilot(t,false) }
func TestBrokerMTLSPilot(t *testing.T) { verifyMTLSPilot(t,true) }

func verifyMTLSPilot(t *testing.T, broker bool) {
 probe:=makeMTLSProbe(t)
 if broker {exerciseBrokerDesktop(t,probe)} else {exerciseDesktop(t,false,probe)}
}

func makeMTLSProbe(t *testing.T) func(*testing.T,uintptr,uint32) {
 dir:=t.TempDir()
 path:=func(name string)string{return filepath.Join(dir,name)}
 openssl:=func(args ...string){
  t.Helper()
  cmd:=exec.Command("openssl",args...)
  cmd.Dir=dir
  if e:=cmd.Run();e!=nil{t.Fatal("fixture certificate",e)}
 }
 write:=func(name,data string){if e:=os.WriteFile(path(name),[]byte(data),0600);e!=nil{t.Fatal(e)}}
 openssl("req","-x509","-newkey","rsa:2048","-nodes","-days","1","-subj","/CN=smoke-root","-keyout","ca.key","-out","ca.pem","-addext","basicConstraints=critical,CA:TRUE","-addext","keyUsage=critical,keyCertSign,cRLSign")
 for _,role:=range []string{"server","client"}{
  openssl("req","-newkey","rsa:2048","-nodes","-subj","/CN="+role,"-keyout",role+".key","-out",role+".csr")
  write("ext","basicConstraints=critical,CA:FALSE\nkeyUsage=critical,digitalSignature\nsubjectAltName=DNS:smoke.test\nextendedKeyUsage="+role+"Auth\n")
  openssl("x509","-req","-in",role+".csr","-days","1","-CA","ca.pem","-CAkey","ca.key","-CAcreateserial","-extfile","ext","-out",role+".pem")
 }
 client,e:=tls.LoadX509KeyPair(path("client.pem"),path("client.key"))
 if e!=nil{t.Fatal(e)}
 write("roles.txt",fmt.Sprintf("%x script\n",sha256.Sum256(client.Certificate[0])))
 roots:=x509.NewCertPool()
 pem,e:=os.ReadFile(path("ca.pem"))
 if e!=nil || !roots.AppendCertsFromPEM(pem){t.Fatal("fixture CA")}
 config:=&tls.Config{ServerName:"smoke.test",Certificates:[]tls.Certificate{client},RootCAs:roots,MinVersion:tls.VersionTLS13,MaxVersion:tls.VersionTLS13}
 probe:=func(t *testing.T,hwnd uintptr,pid uint32){
  listener,e:=net.Listen("tcp4","127.0.0.1:0")
  if e!=nil{t.Fatal(e)}
  addr:=listener.Addr().String()
  _,port,_:=net.SplitHostPort(addr)
  listener.Close()
  tool,e:=jobguard.Prepare(os.Getenv("OBSERVER_FIXTURE"),"--no-config","--pilot-read-only","--tls-port",port,"--tls-cert",path("server.pem"),"--tls-key",path("server.key"),"--tls-client-ca",path("ca.pem"),"--tls-client-allowlist",path("roles.txt"))
  if e!=nil{t.Fatal(e)}
  defer func(){if err:=tool.Stop();err!=nil{t.Error(err)}}()
  if e=tool.Resume();e!=nil{t.Fatal(e)}
  var raw net.Conn
  for i:=0;i<60;i++{
   raw,e=net.DialTimeout("tcp4",addr,100*time.Millisecond)
   if e==nil{break}
   time.Sleep(100*time.Millisecond)
  }
  if e!=nil{t.Fatal("pilot readiness")}
  c:=tls.Client(raw,config)
  defer c.Close()
  c.SetDeadline(time.Now().Add(10*time.Second))
  if e=c.Handshake();e!=nil{t.Fatal("TLS",e)}
  var hello struct{Type,Version string}
  if e=frame(c,&hello);e!=nil || hello.Type!="hello" || hello.Version!="0.4.0"{t.Fatal("pilot hello",e)}
  for _,method:=range []string{"daemon.health","window.getInfo","ui.inspect"}{
   params:=map[string]string{"protocol_version":"0.4.0"}
   if method!="daemon.health"{params["hwnd"]=fmt.Sprintf("0x%X",hwnd)}
   id:="owned-"+method
   b,_:=json.Marshal(map[string]any{"method":method,"id":id,"params":params})
   if e=binary.Write(c,binary.BigEndian,uint32(len(b)));e!=nil{t.Fatal(e)}
   if n,err:=c.Write(b);err!=nil || n!=len(b){t.Fatal("short write")}
   var msg struct{ID string;OK *bool;Error struct{Code,Message string};Result json.RawMessage}
   if e=frame(c,&msg);e!=nil{t.Fatal(method,e)}
   if msg.ID!=id || msg.OK==nil{t.Fatal(method,"missing correlation or status")}
   if method=="ui.inspect"{
    if *msg.OK || msg.Error.Code!="E_ACCESS_DENIED" || msg.Error.Message!="outside pilot scope"{t.Fatal("pilot scope mismatch")}
    t.Log("verified correlated UI inspection refusal")
    continue
   }
   if !*msg.OK || len(msg.Result)==0 || msg.Result[0]!='{'{t.Fatal(method,"missing successful object")}
   if method=="window.getInfo"{
    var win struct{Hwnd,Title string;Pid uint32}
    if e=json.Unmarshal(msg.Result,&win);e!=nil{t.Fatal("window schema")}
    h,err:=strconv.ParseUint(win.Hwnd,0,64)
    if err!=nil || uintptr(h)!=hwnd || win.Pid!=pid || win.Title!="Round trip"{t.Fatalf("window mismatch handle=%t pid=%t title=%t",uintptr(h)==hwnd,win.Pid==pid,win.Title=="Round trip")}
   }
   t.Log(method,"verified TLS 1.3 correlated result")
  }
 }
 return probe
}
