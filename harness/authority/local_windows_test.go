//go:build qualification && mtls

package nativeissuer

import (
 "crypto/rand"
 "encoding/binary"
 "encoding/json"
 "fmt"
 "io"
 "os"
 "path/filepath"
 "strings"
 "testing"
 "time"

 "winbot/nativeissuer/internal/jobguard"
)

func TestSignedLocalPilot(t *testing.T) { verifyLocalPilot(t,false) }
func TestBrokerLocalPilot(t *testing.T) { verifyLocalPilot(t,true) }

func verifyLocalPilot(t *testing.T, broker bool) {
 probe:=makeLocalProbe(t)
 if broker {exerciseBrokerDesktop(t,probe)} else {exerciseDesktop(t,false,probe)}
}

func makeLocalProbe(t *testing.T) func(*testing.T,uintptr,uint32) {
 probe:=func(t *testing.T,hwnd uintptr,pid uint32){
  var nonce [16]byte
  if _,e:=rand.Read(nonce[:]);e!=nil{t.Fatal(e)}
  name:=fmt.Sprintf("wi-public-smoke-%x",nonce)
  cfg:=filepath.Join(t.TempDir(),"readonly.json")
  data:=[]byte(`{"config_version":1,"bind":[{"address":"127.0.0.1","family":"ipv4"}],"port":0,"http_port":0,"https_port":0,"tls_port":0,"rendezvous":[],"enable_update_check":false,"enable_mdns":false,"enable_discovery":false}`)
  if e:=os.WriteFile(cfg,data,0600);e!=nil{t.Fatal(e)}
  tool,e:=jobguard.Prepare(os.Getenv("OBSERVER_FIXTURE"),"--config",cfg,"--headless","--read-only","--no-clipboard","--no-discovery","--no-mdns","--bind","127.0.0.1","--ipv4","--port","0","--pipe-name",name)
  if e!=nil{t.Fatal(e)}
  defer func(){if err:=tool.Stop();err!=nil{t.Error(err)}}()
  if e=tool.Resume();e!=nil{t.Fatal(e)}
  var c *os.File
  for i:=0;i<80;i++{
   c,e=os.OpenFile(`\\.\pipe\`+name,os.O_RDWR,0)
   if e==nil{break}
   time.Sleep(100*time.Millisecond)
  }
  if e!=nil{t.Fatal("local readiness")}
  defer c.Close()
  timer:=time.AfterFunc(10*time.Second,func(){tool.Stop()})
  defer timer.Stop()
  b,_:=json.Marshal(map[string]any{"method":"ui.inspect","id":"owned-form","params":map[string]string{"protocol_version":"0.4.0","hwnd":fmt.Sprintf("0x%X",hwnd)}})
  if e=binary.Write(c,binary.LittleEndian,uint32(len(b)));e!=nil{t.Fatal(e)}
  if n,err:=c.Write(b);err!=nil || n!=len(b){t.Fatal("short write")}
  var size uint32
  if e=binary.Read(c,binary.LittleEndian,&size);e!=nil || size<2 || size>65536{t.Fatal("invalid reply length",e)}
  reply:=make([]byte,size)
  if _,e=io.ReadFull(c,reply);e!=nil{t.Fatal("short reply")}
  type node struct{ID string `json:"automation_id"`;Children []node}
  var msg struct{ID string;OK bool;Result struct{Epoch string `json:"target_epoch"`;Elements []node}}
  if e=json.Unmarshal(reply,&msg);e!=nil || msg.ID!="owned-form" || !msg.OK{t.Fatal("local correlation or status")}
  epoch:=msg.Result.Epoch
  if !strings.HasPrefix(epoch,"v1:") || len(epoch)<4 || len(epoch)>192{t.Fatal("invalid target epoch")}
  counts:=map[string]int{}
  var visit func([]node)
  visit=func(nodes []node){for _,item:=range nodes{counts[item.ID]++;visit(item.Children)}}
  visit(msg.Result.Elements)
  if counts["editor"]!=1 || counts["save"]!=1{t.Fatal("missing or ambiguous selectors")}
  t.Log("verified local correlation, epoch and unique owned selectors")
 }
 return probe
}
