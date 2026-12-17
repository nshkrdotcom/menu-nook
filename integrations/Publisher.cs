using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Security.Cryptography;
using System.Collections.Generic;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using Map = System.Collections.Generic.Dictionary<string,object>;

// The executable has two explicit modes: one bounded stdin report or an
// extension-pinned Chrome Native Messaging session. No discovery or startup hook.
class Publisher {
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength=65536, RecursionLimit=8 };
    static readonly Encoding Utf8 = new UTF8Encoding(false,true);
    static byte[] Read(Stream s,int n) {
        if(n<=0 || n>65536) throw new InvalidDataException();
        byte[] b=new byte[n];
        for(int pos=0;pos<n;) {
            int k=s.Read(b,pos,n-pos);
            if(k==0) throw new EndOfStreamException();
            pos+=k;
        }
        return b;
    }
    static byte[] Frame(Stream s,bool chrome) {
        int size=BitConverter.ToInt32(Read(s,4),0);
        return Read(s,chrome?size:IPAddress.NetworkToHostOrder(size));
    }
    static void Send(Stream s,byte[] bytes,bool chrome) {
        int n=bytes.Length;
        s.Write(BitConverter.GetBytes(chrome?n:IPAddress.HostToNetworkOrder(n)),0,4);
        s.Write(bytes,0,n); s.Flush();
    }
    static Map Grant(string profile,string id) {
        if(!Regex.IsMatch(id,@"\A[a-f0-9]{32}\z")) throw new InvalidDataException();
        string path=Path.Combine(profile,"delivery","publication-"+id+".page");
        using(var file=File.OpenRead(path)) return Json.Deserialize<Map>(Utf8.GetString(Read(file,checked((int)file.Length))));
    }
    static void Report(Map grant,Map report) {
        using(var client=new TcpClient()) {
            client.ReceiveTimeout=5000; client.SendTimeout=1000;
            client.Connect(IPAddress.Loopback,Convert.ToInt32(grant["port"]));
            var stream=client.GetStream();
            using(var mac=new HMACSHA256(Utf8.GetBytes((string)grant["key"]))) {
                byte[] challenge=Frame(stream,false);
                if(challenge.Length!=64) throw new InvalidDataException();
                var expected=mac.ComputeHash(challenge,0,32);
                int diff=0;
                for(int i=0;i<32;i++) diff|=expected[i]^challenge[i+32];
                if(diff!=0) throw new InvalidDataException();
                if(report==null) return;
                byte[] body=Utf8.GetBytes(Json.Serialize(report));
                if(body.Length>32736) throw new InvalidDataException();
                byte[] packet=new byte[32+body.Length];
                Buffer.BlockCopy(challenge,0,packet,0,32);
                Buffer.BlockCopy(body,0,packet,32,body.Length);
                mac.ComputeHash(packet).CopyTo(packet,0);
                Send(stream,packet,false);
                if(Utf8.GetString(Frame(stream,false))!="committed") throw new InvalidDataException();
            }
        }
    }
    static string Id() { return Guid.NewGuid().ToString("N"); }
    static void Chrome(string origin) {
        string path=System.Reflection.Assembly.GetExecutingAssembly().Location+".json";
        var cfg=Json.Deserialize<Map>(File.ReadAllText(path));
        if(origin!=(string)cfg["extension"]) throw new InvalidDataException();
        Stream input=Console.OpenStandardInput(), output=Console.OpenStandardOutput();
        var first=Json.Deserialize<Map>(Utf8.GetString(Frame(input,true)));
        if((string)first["type"]!="request-enrollment") throw new InvalidDataException();
        string site=(string)first["origin"],session=Id();
        var grants=new Dictionary<string,Map>();
        foreach(var entry in (Map)cfg["sources"]) {
            var grant=Grant((string)cfg["profile"],(string)entry.Value);
            if((string)grant["kind"]!="chrome-"+entry.Key || (string)((Map)grant["target"])["origin"]!=site)
                throw new InvalidDataException();
            grants.Add(entry.Key,grant);
        }
        if(!grants.ContainsKey("navigation")) throw new InvalidDataException();
        foreach(var grant in grants.Values) Report(grant,null);
        Send(output,Utf8.GetBytes(Json.Serialize(new {type="approved",origin=site,
            document=grants.ContainsKey("document"),interaction=grants.ContainsKey("interaction")})),true);
        for(;;) {
            var msg=Json.Deserialize<Map>(Utf8.GetString(Frame(input,true)));
            string kind=(string)msg["type"];
            var data=new Map {{"document",msg["document"]}};
            if(kind=="document") data.Add("text",msg["text"]);
            else {
                data.Add("operation",msg["operation"]);
                if(kind=="navigation") {
                    if((string)first["tab"]!=(string)msg["tab"]) throw new InvalidDataException();
                    data.Add("tab",msg["tab"]); data.Add("url",msg["url"]);
                } else data.Add("target",msg["target"]);
            }
            Report(grants[kind],new Map {{"session",session},{"scope",site},{"data",data}});
        }
    }
    static int Main(string[] args) {
        try {
            if(args.Length==3 && args[0]=="publish") {
                // Windows PowerShell can prefix redirected UTF-8 with a BOM.
                var input=Console.OpenStandardInput();
                byte[] line=new byte[32768];
                int used=0;
                while(used<line.Length) {
                    int n=input.Read(line,used,line.Length-used);
                    if(n==0) break;
                    used+=n;
                }
                if(used==line.Length) throw new InvalidDataException();
                var report=Json.Deserialize<Map>(Utf8.GetString(line,0,used).TrimStart('\uFEFF'));
                Report(Grant(args[1],args[2]),report);
            } else Chrome(args[0]);
            return 0;
        } catch { return 1; }
    }
}
