import Foundation
let c=URLSessionConfiguration.ephemeral; c.urlCache=nil; c.httpMaximumConnectionsPerHost=12
let s=URLSession(configuration:c)
func go(_ m:String,_ p:String,_ n:Int) async {
  var r=URLRequest(url:URL(string:"http://127.0.0.1:8765/\(p)")!,timeoutInterval:30); r.httpMethod=m
  r.setValue("sig-\(UUID().uuidString.prefix(8))",forHTTPHeaderField:"Authorization")
  do { let resp = m=="PUT" ? try await s.upload(for:r,from:Data(count:n)).1 : try await s.data(for:r).1
    print("CLIENT",m,p,n,"->",(resp as! HTTPURLResponse).statusCode) } catch { print("CLIENT",m,p,n,"-> error",(error as NSError).code) }
}
for mode in ["head","body","whole"] { for n in [1,400_000,8_000_000] {
  await go("GET","warm",0)
  await go("PUT","drop-\(mode)-warm\(n)",n)
} }
await go("GET","warm",0); await go("GET","drop-head-get",0)
