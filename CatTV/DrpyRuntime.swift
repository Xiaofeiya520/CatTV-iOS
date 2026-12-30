import Foundation
import WebKit
import UIKit

// MARK: - Panda 内置源（DRPY 脚本运行时）
//
// PandaTv（7788dev/PandaTv，MIT）内置源是 DRPY JavaScript 脚本：爱看（官方）、
// 懂片帝、厂长资源。CatTV 把这三个脚本内置，用隐藏 WKWebView 执行脚本，
// 脚本的网络请求经 Swift 桥走 URLSession（可带自定义头/Cookie），
// DOM 选择器（pdfa/pdfh）在网页环境里用 DOMParser 实现。
// 源地址形如 drpy://ikanpp，在源列表里和普通 CMS 源一样选取/删除。

enum PandaBuiltin {
    static let all: [(key: String, name: String)] = [
        ("ikanpp", "爱看（官方）"),
        ("dongpiandi", "懂片帝"),
        ("changzhang", "厂长资源"),
    ]
    static func isDrpy(_ url: String) -> Bool { url.hasPrefix("drpy://") }
    static func key(from url: String) -> String { String(url.dropFirst("drpy://".count)) }
    static func categories(for key: String) -> [CMSCategory] {
        switch key {
        case "ikanpp":
            return [CMSCategory(id: "movie", name: "电影"),
                    CMSCategory(id: "tv", name: "电视剧"),
                    CMSCategory(id: "anime", name: "动漫"),
                    CMSCategory(id: "variety", name: "综艺")]
        case "dongpiandi":
            return [CMSCategory(id: "movie", name: "电影"),
                    CMSCategory(id: "series", name: "电视剧"),
                    CMSCategory(id: "anime", name: "动漫"),
                    CMSCategory(id: "variety", name: "综艺"),
                    CMSCategory(id: "short_drama", name: "短剧")]
        case "changzhang":
            return [CMSCategory(id: "zuixindianying", name: "电影"),
                    CMSCategory(id: "meijutt", name: "电视剧"),
                    CMSCategory(id: "fanju", name: "动漫"),
                    CMSCategory(id: "dbtop250", name: "豆瓣Top250"),
                    CMSCategory(id: "gaofenyingshi", name: "高分影视")]
        default:
            return []
        }
    }
}

enum DrpyError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

final class DrpyRuntime: NSObject, WKScriptMessageHandler {
    static let shared = DrpyRuntime()

    private var webViews: [String: WKWebView] = [:]
    private var readyKeys: Set<String> = []
    private var continuations: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var tails: [String: Task<Void, Never>] = [:]
    private let lock = NSLock()

    /// 同一源的脚本调用串行执行（脚本内有会话等全局状态），不同源并行
    func call(key: String, action: String, input: String = "", page: Int = 1,
              category: String = "", keyword: String = "") async throws -> [String: Any] {
        lock.lock()
        let previous = tails[key]
        let task = Task { () throws -> [String: Any] in
            await previous?.value
            return try await self.perform(key: key, action: action, input: input,
                                          page: page, category: category, keyword: keyword)
        }
        tails[key] = Task { _ = try? await task.value }
        lock.unlock()
        return try await task.value
    }

    @MainActor
    private func perform(key: String, action: String, input: String, page: Int,
                         category: String, keyword: String) async throws -> [String: Any] {
        let webView = try await ensureWebView(key: key)
        let callID = UUID().uuidString
        let args: [String: Any] = ["id": callID, "action": action, "input": input,
                                   "page": page, "category": category, "keyword": keyword]
        let argsJSON = String(data: (try? JSONSerialization.data(withJSONObject: args)) ?? Data(),
                              encoding: .utf8) ?? "{}"
        return try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            continuations[callID] = continuation
            lock.unlock()
            webView.evaluateJavaScript("window.__drpyRun(\(argsJSON))") { _, error in
                if let error = error {
                    self.finish(callID: callID, result: .failure(
                        DrpyError.message("源脚本执行失败：\(error.localizedDescription)")))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: 40_000_000_000)
                self.finish(callID: callID, result: .failure(
                    DrpyError.message("源加载超时")))
            }
        }
    }

    private func finish(callID: String, result: Result<[String: Any], Error>) {
        lock.lock()
        let continuation = continuations.removeValue(forKey: callID)
        lock.unlock()
        continuation?.resume(with: result)
    }

    @MainActor
    private func ensureWebView(key: String) async throws -> WKWebView {
        if let existing = webViews[key], readyKeys.contains(key) { return existing }
        guard let script = Self.script(for: key) else {
            throw DrpyError.message("未知内置源")
        }
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "drpy")
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        webView.isHidden = true
        webViews[key] = webView
        webView.loadHTMLString("<html><head><meta charset=\"utf-8\"></head><body></body></html>",
                               baseURL: URL(string: "https://localhost/"))
        // 等页面就绪后注入运行时 + 源脚本
        for _ in 0..<50 {
            if !webView.isLoading { break }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        _ = try await webView.evaluateJavaScript(Self.runtimeJS)
        _ = try await webView.evaluateJavaScript("window.__drpyKey=\"\(key)\"")
        _ = try await webView.evaluateJavaScript(script)
        readyKeys.insert(key)
        return webView
    }

    // MARK: 脚本桥：网络请求 + 结果回传

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let type = body["type"] as? String else { return }
        if type == "result", let callID = body["id"] as? String {
            if let errorText = body["error"] as? String, !errorText.isEmpty {
                finish(callID: callID, result: .failure(DrpyError.message(errorText)))
            } else if let json = body["json"] as? String,
                      let data = json.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                finish(callID: callID, result: .success(obj))
            } else {
                finish(callID: callID, result: .failure(DrpyError.message("源返回数据无法解析")))
            }
        } else if type == "req", let reqID = body["id"] as? String,
                  let urlString = body["url"] as? String {
            let method = (body["method"] as? String) ?? "GET"
            let headers = (body["headers"] as? [String: Any]) ?? [:]
            let payload = body["body"] as? String
            let key = (body["key"] as? String) ?? ""
            Task { await self.doRequest(key: key, reqID: reqID, urlString: urlString,
                                        method: method, headers: headers, payload: payload) }
        }
    }

    private func doRequest(key: String, reqID: String, urlString: String, method: String,
                           headers: [String: Any], payload: String?) async {
        var result: [String: Any] = ["code": 0, "content": "", "url": urlString, "headers": [:]]
        if let url = URL(string: urlString) {
            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = 20
            request.httpShouldSetCookies = false // Cookie 由脚本自己管理（会话逻辑在脚本里）
            for (name, value) in headers {
                request.setValue(String(describing: value), forHTTPHeaderField: name)
            }
            if let payload = payload, !payload.isEmpty {
                request.httpBody = payload.data(using: .utf8)
            }
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieAcceptPolicy = .never
            let session = URLSession(configuration: config)
            if let (data, response) = try? await session.data(for: request) {
                result["content"] = String(data: data, encoding: .utf8)
                    ?? String(decoding: data, as: UTF8.self)
                result["url"] = response.url?.absoluteString ?? urlString
                if let http = response as? HTTPURLResponse {
                    result["code"] = http.statusCode
                    var headerDict: [String: String] = [:]
                    for (name, value) in http.allHeaderFields {
                        headerDict[String(describing: name)] = String(describing: value)
                    }
                    result["headers"] = headerDict
                }
            }
        }
        let json = String(data: (try? JSONSerialization.data(withJSONObject: result)) ?? Data(),
                          encoding: .utf8) ?? "{}"
        await MainActor.run {
            self.webViews[key]?.evaluateJavaScript(
                "window.__drpyResolveReq(\(Self.jsString(reqID)), \(json))",
                completionHandler: nil)
        }
    }

    private static func jsString(_ value: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [value])) ?? Data()
        let text = String(data: data, encoding: .utf8) ?? "[\"\"]"
        return String(text.dropFirst().dropLast())
    }

    private static func script(for key: String) -> String? {
        guard let base64 = scriptBase64[key],
              let data = Data(base64Encoded: base64) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}


extension DrpyRuntime {
    static let runtimeJS = ##"""
// DRPY 运行时：pdfa/pdfh 选择器、req 网络桥、CryptoJS HmacSHA256、__drpyRun 调度
(function(){
var reqSeq=0, reqPending={};
window.__drpyResolveReq=function(id,result){var p=reqPending[id];if(p){delete reqPending[id];p(result);}};
window.req=function(url,options){
  options=options||{};
  return new Promise(function(resolve){
    var id='r'+(++reqSeq);
    reqPending[id]=resolve;
    window.webkit.messageHandlers.drpy.postMessage({type:'req',id:id,key:window.__drpyKey||'',
      url:String(url),method:options.method||'GET',headers:options.headers||{},
      body:options.body!=null?String(options.body):''});
  });
};
window.joinUrl=function(base,path){
  try{return new URL(path,base).href;}catch(e){return path;}
};
function parseDoc(html){
  return new DOMParser().parseFromString(String(html||''),'text/html');
}
function findEl(doc,sel){
  try{
    var root=doc.body&&doc.body.firstElementChild;
    if(root&&root.matches&&root.matches(sel))return root;
    return doc.querySelector(sel);
  }catch(e){return null;}
}
window.pdfa=function(html,sel){
  var doc=parseDoc(html),out=[];
  try{
    doc.querySelectorAll(sel).forEach(function(el){out.push(el.outerHTML);});
  }catch(e){}
  return out;
};
window.pdfh=function(html,rule){
  var parts=String(rule||'').split('&&');
  var sel=parts[0],attr=parts[1]||'Text';
  var doc=parseDoc(html);
  var el=findEl(doc,sel);
  if(!el)return '';
  if(attr==='Text'||attr==='text')return (el.textContent||'').trim();
  if(attr==='Html'||attr==='html')return el.innerHTML||'';
  return el.getAttribute(attr)||'';
};
// 纯 JS SHA-256 / HMAC（懂片帝签名用）
function sha256Bytes(ascii){
  function rr(v,a){return (v>>>a)|(v<<(32-a));}
  var maxWord=Math.pow(2,32),result=[];
  var words=[],asciiBitLength=ascii.length*8;
  var hash=sha256Bytes.h=sha256Bytes.h||[],k=sha256Bytes.k=sha256Bytes.k||[];
  var primeCounter=k.length,isComposite={};
  for(var candidate=2;primeCounter<64;candidate++){
    if(!isComposite[candidate]){
      for(var i=0;i<313;i+=candidate){isComposite[i]=candidate;}
      hash[primeCounter]=(Math.pow(candidate,.5)*maxWord)|0;
      k[primeCounter++]=(Math.pow(candidate,1/3)*maxWord)|0;
    }
  }
  ascii+='\x80';
  while(ascii.length%64-56)ascii+='\x00';
  for(var i=0;i<ascii.length;i++){
    var j=ascii.charCodeAt(i);
    if(j>>8)return null;
    words[i>>2]|=j<<((3-i)%4)*8;
  }
  words[words.length]=(asciiBitLength/maxWord)|0;
  words[words.length]=asciiBitLength;
  for(var j=0;j<words.length;){
    var w=words.slice(j,j+=16),oldHash=hash;
    hash=hash.slice(0,8);
    for(var i=0;i<64;i++){
      var w15=w[i-15],w2=w[i-2];
      var a=hash[0],e=hash[4];
      var temp1=hash[7]
        +(rr(e,6)^rr(e,11)^rr(e,25))
        +((e&hash[5])^((~e)&hash[6]))
        +k[i]
        +(w[i]=(i<16)?w[i]:(w[i-16]
          +(rr(w15,7)^rr(w15,18)^(w15>>>3))
          +w[i-7]
          +(rr(w2,17)^rr(w2,19)^(w2>>>10))
        )|0);
      var temp2=(rr(a,2)^rr(a,13)^rr(a,22))
        +((a&hash[1])^(a&hash[2])^(hash[1]&hash[2]));
      hash=[(temp1+temp2)|0].concat(hash);
      hash[4]=(hash[4]+temp1)|0;
    }
    for(var i=0;i<8;i++){hash[i]=(hash[i]+oldHash[i])|0;}
  }
  for(var i=0;i<8;i++){
    for(var j=3;j+1;j--){
      var b=(hash[i]>>(j*8))&255;
      result.push(b);
    }
  }
  return result;
}
function utf8Bytes(str){
  var utf8=unescape(encodeURIComponent(str)),out=[];
  for(var i=0;i<utf8.length;i++)out.push(utf8.charCodeAt(i));
  return out;
}
function bytesToAscii(bytes){
  var s='';for(var i=0;i<bytes.length;i++)s+=String.fromCharCode(bytes[i]);return s;
}
function hmacSha256Hex(message,key){
  var keyBytes=utf8Bytes(String(key));
  if(keyBytes.length>64)keyBytes=sha256Bytes(bytesToAscii(keyBytes));
  while(keyBytes.length<64)keyBytes.push(0);
  var oPad=[],iPad=[];
  for(var i=0;i<64;i++){oPad.push(keyBytes[i]^0x5c);iPad.push(keyBytes[i]^0x36);}
  var inner=sha256Bytes(bytesToAscii(iPad.concat(utf8Bytes(String(message)))));
  var outer=sha256Bytes(bytesToAscii(oPad.concat(inner)));
  return outer.map(function(b){return ('0'+b.toString(16)).slice(-2);}).join('');
}
window.CryptoJS={
  enc:{Hex:{}},
  HmacSHA256:function(message,key){
    var hex=hmacSha256Hex(message,key);
    return {toString:function(){return hex;}};
  }
};
window.__drpyRun=async function(args){
  function post(payload){
    payload.type='result';payload.id=args.id;
    window.webkit.messageHandlers.drpy.postMessage(payload);
  }
  try{
    var rule=window.rule;
    if(!rule)throw Error('源脚本未加载');
    var host=String(rule.host||'').replace(/\/+$/,'');
    var ctx={
      host:host,headers:rule.headers||{},page:args.page||1,
      category:args.category||'',keyword:args.keyword||'',id:args.input||'',url:'',
      absolute:function(u){return joinUrl(host+'/',u);},
      pd:function(html,sel){return pdfh(html,sel);}
    };
    ctx.fetch=async function(u,options){
      options=options||{};
      var headers=Object.assign({},rule.headers||{},options.headers||{});
      var res=await req(joinUrl(host+'/',u),{method:options.method||'GET',headers:headers,body:options.body});
      return {content:res.content,url:res.url,code:res.code,headers:res.headers};
    };
    ctx.request=async function(u,options){return (await ctx.fetch(u,options)).content;};
    ctx.json=async function(u,options){return JSON.parse((await ctx.fetch(u,options)).content);};
    var fn,input;
    if(args.action==='home'){
      fn=rule['推荐']||rule['一级'];
      input=joinUrl(host+'/',rule.homeUrl||'/');
    }else if(args.action==='category'){
      fn=rule['一级'];
      var tpl=String(rule.url||'');
      if(ctx.page>1){tpl=tpl.replace(/\[([^\]]+)\]/g,'$1');}
      else{tpl=tpl.replace(/\[[^\]]+\]/g,'');}
      input=joinUrl(host+'/',tpl.split('fyclass').join(args.category).split('fypage').join(String(ctx.page)));
    }else if(args.action==='search'){
      fn=rule['搜索']||rule['一级'];
      input=joinUrl(host+'/',String(rule.searchUrl||'')
        .split('**').join(encodeURIComponent(args.keyword))
        .split('fypage').join(String(ctx.page)));
    }else if(args.action==='detail'){
      fn=rule['二级'];input=args.input;
    }else if(args.action==='lazy'){
      fn=rule.lazy;input=args.input;
    }
    if(typeof fn!=='function')throw Error('源不支持此操作');
    var result=await fn(input,ctx);
    post({json:JSON.stringify(result||{})});
  }catch(e){
    post({error:String(e&&e.message||e)});
  }
};
})();

"""##

    static let scriptBase64: [String: String] = [
        "ikanpp":
            "Ly8gUGFuZGEgZHJweSBydWxlOiDniLHnnIvlrpjmlrnjgILlj6rkv53nlZkgb2ZmaWNpYWw6Ku+8jOS4jeWbnumAgOWIsOaZrumA" +
            "mumHh+mbhue6v+i3r+OAggp2YXIgcnVsZSA9IHsKICB0aXRsZTogJ+eIseeci++8iOWumOaWue+8iScsCiAgaG9zdDogJ2h0dHBz" +
            "Oi8vd3d3LmlrYW5wcC5jb20nLAogIGNsYXNzX25hbWU6ICfnlLXlvbEm5Ymn6ZuGJuWKqOa8qybnu7zoibonLAogIGNsYXNzX3Vy" +
            "bDogJ21vdmllJnR2JmFuaW1lJnZhcmlldHknLAogIGhvbWVVcmw6ICcvJywKICB1cmw6ICcvZnljbGFzcz9wYWdlPWZ5cGFnZScs" +
            "CiAgc2VhcmNoVXJsOiAnL3NlYXJjaD9xPSoqJnBhZ2U9ZnlwYWdlJywKICBoZWFkZXJzOiB7ICdVc2VyLUFnZW50JzogJ01vemls" +
            "bGEvNS4wIChXaW5kb3dzIE5UIDEwLjA7IFdpbjY0OyB4NjQpIEFwcGxlV2ViS2l0LzUzNy4zNiAoS0hUTUwsIGxpa2UgR2Vja28p" +
            "IENocm9tZS8xMTQuMC4wLjAgU2FmYXJpLzUzNy4zNicgfSwKICDmjqjojZA6IGlrYW5MaXN0LAogIOS4gOe6pzogaWthbkxpc3Qs" +
            "CiAg5pCc57SiOiBpa2FuTGlzdCwKICDkuoznuqc6IGFzeW5jIGZ1bmN0aW9uKGlucHV0LCBjdHgpIHsKICAgIHZhciBtYXRjaCA9" +
            "IGlucHV0Lm1hdGNoKC9cL3RpdGxlXC8oaWtcZCspLyk7CiAgICBpZiAoIW1hdGNoKSB0aHJvdyBFcnJvcign54ix55yL6K+m5oOF" +
            "5Zyw5Z2A5peg5pWIJyk7CiAgICB2YXIgY2Fub25pY2FsID0gY3R4Lmhvc3QgKyAnL3RpdGxlLycgKyBtYXRjaFsxXTsKICAgIGN0" +
            "eC51cmwgPSBjYW5vbmljYWw7CiAgICB2YXIgbGluZXNVcmwgPSAnL2FwaS9saW5lcz90aXRsZT0nICsgbWF0Y2hbMV07CiAgICB2" +
            "YXIgb3B0aW9ucyA9IHsgaGVhZGVyczogaWthbkhlYWRlcnMoY3R4LCBjYW5vbmljYWwpIH07CiAgICBhd2FpdCBQcm9taXNlLnJl" +
            "c29sdmUoKTsKICAgIHZhciByZXN1bHRzID0gYXdhaXQgUHJvbWlzZS5hbGwoW2N0eC5mZXRjaChjYW5vbmljYWwpLCBjdHguanNv" +
            "bihsaW5lc1VybCwgb3B0aW9ucyldKTsKICAgIHZhciBodG1sID0gcmVzdWx0c1swXS5jb250ZW50OwogICAgdmFyIG1ldGFkYXRh" +
            "ID0gaWthbk1ldGFkYXRhKGh0bWwpOwogICAgdmFyIHN0YXRlID0gcmVzdWx0c1sxXTsKICAgIGZvciAodmFyIGF0dGVtcHQgPSAx" +
            "OyBzdGF0ZS5wZW5kaW5nICYmIGF0dGVtcHQgPCAzOyBhdHRlbXB0KyspIHsKICAgICAgc3RhdGUgPSBhd2FpdCBjdHguanNvbihs" +
            "aW5lc1VybCArICcmd2FpdD0xJywgb3B0aW9ucyk7CiAgICB9CiAgICBpZiAoc3RhdGUucGVuZGluZykgdGhyb3cgRXJyb3IoJ+eI" +
            "seeci+ato+WcqOWKoOi9vemAiembhu+8jOivt+eojeWQjumHjeivlScpOwogICAgdmFyIHNlYXNvbiA9IHN0YXRlLmRlZmF1bHRT" +
            "ZWFzb24gfHwgKHN0YXRlLmxpbmVzICYmIHN0YXRlLmxpbmVzWzBdICYmIHN0YXRlLmxpbmVzWzBdLnNlYXNvbik7CiAgICB2YXIg" +
            "bGluZXMgPSAoc3RhdGUubGluZXMgfHwgW10pLmZpbHRlcihmdW5jdGlvbihsaW5lKSB7CiAgICAgIHJldHVybiBpa2FuT2ZmaWNp" +
            "YWxJZChsaW5lLnNvdXJjZUlkKSAmJiAhbGluZS5hZEludHJvICYmICghc2Vhc29uIHx8ICFsaW5lLnNlYXNvbiB8fCBTdHJpbmco" +
            "bGluZS5zZWFzb24pID09PSBTdHJpbmcoc2Vhc29uKSk7CiAgICB9KTsKICAgIHZhciBuYW1lcyA9IFtdLCBwbGF5bGlzdHMgPSBb" +
            "XTsKICAgIGxpbmVzLnNsaWNlKDAsIDY0KS5mb3JFYWNoKGZ1bmN0aW9uKGxpbmUpIHsKICAgICAgdmFyIGVwaXNvZGVzID0gKGxp" +
            "bmUuZXBpc29kZXMgfHwgW10pLmZpbHRlcihmdW5jdGlvbihlcGlzb2RlKSB7CiAgICAgICAgcmV0dXJuIGVwaXNvZGUubmFtZSAm" +
            "JiBpa2FuT2ZmaWNpYWxQYXRoKGVwaXNvZGUudXJsLCBsaW5lLnNvdXJjZUlkLCBjdHguaG9zdCk7CiAgICAgIH0pOwogICAgICBp" +
            "ZiAoIWVwaXNvZGVzLmxlbmd0aCkgcmV0dXJuOwogICAgICBuYW1lcy5wdXNoKGlrYW5MYWJlbChsaW5lLnNvdXJjZU5hbWUgfHwg" +
            "bGluZS5zb3VyY2VJZCkpOwogICAgICBwbGF5bGlzdHMucHVzaChlcGlzb2Rlcy5tYXAoZnVuY3Rpb24oZXBpc29kZSkgewogICAg" +
            "ICAgIHJldHVybiBpa2FuTGFiZWwoZXBpc29kZS5uYW1lKSArICckJyArIGVuY29kZVVSSUNvbXBvbmVudChKU09OLnN0cmluZ2lm" +
            "eSh7IHBhdGg6IGVwaXNvZGUudXJsLCByZWZlcmVyOiBjYW5vbmljYWwsIGxpbmU6IGxpbmUuc291cmNlSWQgfSkpOwogICAgICB9" +
            "KS5qb2luKCcjJykpOwogICAgfSk7CiAgICB2YXIgdGl0bGUgPSBtZXRhZGF0YS5uYW1lIHx8IHBkZmgoaHRtbCwgJ2gxJiZUZXh0" +
            "Jyk7CiAgICB2YXIgeWVhciA9IFN0cmluZyhtZXRhZGF0YS5kYXRlUHVibGlzaGVkIHx8ICcnKS5tYXRjaCgvXGR7NH0vKSB8fCBw" +
            "ZGZoKGh0bWwsICd0aXRsZSYmVGV4dCcpLm1hdGNoKC9cKChcZHs0fSlcKS8pOwogICAgdmFyIGNvdW50cmllcyA9IG1ldGFkYXRh" +
            "LmNvdW50cnlPZk9yaWdpbjsKICAgIHZhciBpbWFnZSA9IG1ldGFkYXRhLmltYWdlOwogICAgdmFyIGdlbnJlcyA9IEFycmF5Lmlz" +
            "QXJyYXkobWV0YWRhdGEuZ2VucmUpID8gbWV0YWRhdGEuZ2VucmUuam9pbignICcpIDogU3RyaW5nKG1ldGFkYXRhLmdlbnJlIHx8" +
            "ICcnKTsKICAgIHJldHVybiB7IHZvZF9pZDogaW5wdXQsIHZvZF9uYW1lOiB0aXRsZSwgdm9kX3llYXI6IHllYXIgPyB5ZWFyWzFd" +
            "IHx8IHllYXJbMF0gOiAnJywKICAgICAgdHlwZV9uYW1lOiAv5Yqo5ryrfOWKqOeUuy8udGVzdChnZW5yZXMpID8gJ+WKqOa8qycg" +
            "OiBtZXRhZGF0YVsnQHR5cGUnXSA9PT0gJ01vdmllJyA/ICfnlLXlvbEnIDogJ+eUteinhuWJpycsCiAgICAgIHZvZF9hcmVhOiBj" +
            "b3VudHJpZXMgPyAoQXJyYXkuaXNBcnJheShjb3VudHJpZXMpID8gY291bnRyaWVzLm1hcChmdW5jdGlvbihyb3cpIHsgcmV0dXJu" +
            "IHJvdy5uYW1lIHx8IHJvdzsgfSkuam9pbignICcpIDogY291bnRyaWVzLm5hbWUgfHwgY291bnRyaWVzKSA6ICcnLAogICAgICB2" +
            "b2RfcGljOiB0eXBlb2YgaW1hZ2UgPT09ICdzdHJpbmcnID8gaW1hZ2UgOiBBcnJheS5pc0FycmF5KGltYWdlKSA/IGltYWdlWzBd" +
            "IDogaW1hZ2UgJiYgaW1hZ2UudXJsIHx8ICcnLAogICAgICB2b2RfY29udGVudDogbWV0YWRhdGEuZGVzY3JpcHRpb24gfHwgJycs" +
            "IHZvZF9wbGF5X2Zyb206IG5hbWVzLmpvaW4oJyQkJCcpLCB2b2RfcGxheV91cmw6IHBsYXlsaXN0cy5qb2luKCckJCQnKSB9Owog" +
            "IH0sCiAgbGF6eTogYXN5bmMgZnVuY3Rpb24oaW5wdXQsIGN0eCkgewogICAgdmFyIGVudHJ5ID0gSlNPTi5wYXJzZShkZWNvZGVV" +
            "UklDb21wb25lbnQoaW5wdXQpKTsKICAgIGlmICghaWthbk9mZmljaWFsUGF0aChlbnRyeS5wYXRoLCBlbnRyeS5saW5lLCBjdHgu" +
            "aG9zdCkgfHwgIS9eXC90aXRsZVwvaWtcZCskLy50ZXN0KFN0cmluZyhlbnRyeS5yZWZlcmVyIHx8ICcnKS5zbGljZShjdHguaG9z" +
            "dC5sZW5ndGgpKQogICAgICB8fCAhU3RyaW5nKGVudHJ5LnJlZmVyZXIgfHwgJycpLnN0YXJ0c1dpdGgoY3R4Lmhvc3QgKyAnLycp" +
            "KSB0aHJvdyBFcnJvcign54ix55yL5a6Y5pa55pKt5pS+5YWl5Y+j5peg5pWIJyk7CiAgICB2YXIgcmVzcG9uc2UgPSBhd2FpdCBp" +
            "a2FuUGxheShjdHgsIGVudHJ5KTsKICAgIGlmIChpa2FuUGxheVVuYXZhaWxhYmxlKHJlc3BvbnNlKSkgcmVzcG9uc2UgPSBhd2Fp" +
            "dCBpa2FuUGxheShjdHgsIGVudHJ5KTsKICAgIGlmIChyZXNwb25zZS5jb2RlIDwgMjAwIHx8IHJlc3BvbnNlLmNvZGUgPj0gMzAw" +
            "KSB0aHJvdyBFcnJvcign54ix55yL5a6Y5pa557q/6Lev5pqC5pe25LiN5Y+v55So77yISFRUUCAnICsgcmVzcG9uc2UuY29kZSAr" +
            "ICfvvIknKTsKICAgIHZhciBtZWRpYTsKICAgIHRyeSB7IG1lZGlhID0gSlNPTi5wYXJzZShyZXNwb25zZS5jb250ZW50KTsgfSBj" +
            "YXRjaCAoXykgeyB0aHJvdyBFcnJvcign54ix55yL6L+U5Zue5LqG5peg5pWI55qE5pKt5pS+5pWw5o2uJyk7IH0KICAgIGlmICht" +
            "ZWRpYS5lcnJvciA9PT0gJ3VuYXZhaWxhYmxlJykgdGhyb3cgRXJyb3IoJ+eIseeci+WumOaWuee6v+i3r+aaguaXtuS4jeWPr+eU" +
            "qCcpOwogICAgaWYgKG1lZGlhLmxpbmUgIT09IGVudHJ5LmxpbmUgfHwgIWlrYW5PZmZpY2lhbElkKG1lZGlhLmxpbmUpIHx8ICEv" +
            "Xmh0dHBzOlwvXC8vaS50ZXN0KG1lZGlhLnVybCB8fCAnJykpIHsKICAgICAgdGhyb3cgRXJyb3IoJ+eIseeci+ayoeaciei/lOWb" +
            "nuaJgOmAieWumOaWuee6v+i3r+eahOWqkuS9k+WcsOWdgCcpOwogICAgfQogICAgdmFyIHR5cGUgPSBtZWRpYS5raW5kID09PSAn" +
            "bXA0JyA/ICdtcDQnIDogL14oaGxzfG0zdTgpJC8udGVzdChtZWRpYS5raW5kKSA/ICdobHMnIDogdW5kZWZpbmVkOwogICAgcmV0" +
            "dXJuIHsgcGFyc2U6IDAsIHVybDogbWVkaWEudXJsLCAuLi4odHlwZSA/IHsgdHlwZTogdHlwZSB9IDoge30pLCBoZWFkZXI6IG1l" +
            "ZGlhLmhlYWRlcnMgfHwgbWVkaWEuaGVhZGVyIHx8IHt9IH07CiAgfSwKfTsKCmZ1bmN0aW9uIGlrYW5MYWJlbCh2YWx1ZSkgeyBy" +
            "ZXR1cm4gU3RyaW5nKHZhbHVlIHx8ICcnKS50cmltKCkucmVwbGFjZSgvWyQjXS9nLCAnICcpOyB9CgpmdW5jdGlvbiBpa2FuT2Zm" +
            "aWNpYWxJZCh2YWx1ZSkgeyByZXR1cm4gL15vZmZpY2lhbDpbYS16MC05Xy1dezEsMjR9JC8udGVzdChTdHJpbmcodmFsdWUgfHwg" +
            "JycpKTsgfQoKZnVuY3Rpb24gaWthbk9mZmljaWFsUGF0aCh2YWx1ZSwgbGluZSwgaG9zdCkgewogIGlmICghaWthbk9mZmljaWFs" +
            "SWQobGluZSkgfHwgdHlwZW9mIHZhbHVlICE9PSAnc3RyaW5nJykgcmV0dXJuIGZhbHNlOwogIHZhciBwYXRoID0gdmFsdWUuc3Rh" +
            "cnRzV2l0aChob3N0ICsgJy8nKSA/IHZhbHVlLnNsaWNlKGhvc3QubGVuZ3RoKSA6IHZhbHVlOwogIGlmICghL15cL2FwaVwvcGxh" +
            "eVw/Ly50ZXN0KHBhdGgpIHx8ICEvWz8mXWV4YWN0PTEoPzomfCQpLy50ZXN0KHBhdGgpKSByZXR1cm4gZmFsc2U7CiAgdHJ5IHsg" +
            "cmV0dXJuIGRlY29kZVVSSUNvbXBvbmVudCgocGF0aC5tYXRjaCgvWz8mXWxpbmU9KFteJl0qKS8pIHx8IFtdKVsxXSB8fCAnJykg" +
            "PT09IGxpbmU7IH0gY2F0Y2ggKF8pIHsgcmV0dXJuIGZhbHNlOyB9Cn0KCmZ1bmN0aW9uIGlrYW5IZWFkZXJzKGN0eCwgcmVmZXJl" +
            "cikgewogIHJldHVybiB7IC4uLmN0eC5oZWFkZXJzLCBSZWZlcmVyOiByZWZlcmVyLCBBY2NlcHQ6ICdhcHBsaWNhdGlvbi9qc29u" +
            "JywgJ1NlYy1GZXRjaC1TaXRlJzogJ3NhbWUtb3JpZ2luJywgJ1NlYy1GZXRjaC1Nb2RlJzogJ2NvcnMnIH07Cn0KCmZ1bmN0aW9u" +
            "IGlrYW5QbGF5VW5hdmFpbGFibGUocmVzcG9uc2UpIHsKICBpZiAocmVzcG9uc2UuY29kZSA9PT0gNDAxIHx8IHJlc3BvbnNlLmNv" +
            "ZGUgPT09IDQwMyB8fCByZXNwb25zZS5jb2RlID09PSA0MjQpIHJldHVybiB0cnVlOwogIHRyeSB7CiAgICB2YXIgbWVkaWEgPSBK" +
            "U09OLnBhcnNlKHJlc3BvbnNlLmNvbnRlbnQpOwogICAgcmV0dXJuIG1lZGlhICYmIG1lZGlhLmVycm9yID09PSAndW5hdmFpbGFi" +
            "bGUnOwogIH0gY2F0Y2ggKF8pIHsgcmV0dXJuIGZhbHNlOyB9Cn0KCmFzeW5jIGZ1bmN0aW9uIGlrYW5QbGF5KGN0eCwgZW50cnkp" +
            "IHsKICAvLyDliIfpm4blkozph43or5Xpg73kvb/nlKjni6znq4vkvJror53vvIzkuIrkuIDova7nmoQgQ29va2llIOS8muWvvOiH" +
            "tOaSreaUvuaOpeWPo+i/lOWbniA0MjTjgIIKICB2YXIgaGVhZGVycyA9IGlrYW5IZWFkZXJzKGN0eCwgZW50cnkucmVmZXJlcik7" +
            "CiAgdmFyIHJlc3BvbnNlID0gYXdhaXQgcmVxKGN0eC5ob3N0ICsgJy9fX2ZvcnRyZXNzL3BsYXktc2Vzc2lvbicsIHsgbWV0aG9k" +
            "OiAnUE9TVCcsCiAgICBoZWFkZXJzOiB7IC4uLmhlYWRlcnMsICdDb250ZW50LVR5cGUnOiAnYXBwbGljYXRpb24vanNvbicgfSwg" +
            "Ym9keTogSlNPTi5zdHJpbmdpZnkoeyB3ZDogZmFsc2UsIHRzOiBEYXRlLm5vdygpIH0pIH0pOwogIGlmIChyZXNwb25zZS5jb2Rl" +
            "IDwgMjAwIHx8IHJlc3BvbnNlLmNvZGUgPj0gMzAwKSB0aHJvdyBFcnJvcign54ix55yL5pKt5pS+6K6/6Zeu5Lya6K+d6I635Y+W" +
            "5aSx6LSl77yISFRUUCAnICsgcmVzcG9uc2UuY29kZSArICfvvIknKTsKICB2YXIgZGF0YSA9IEpTT04ucGFyc2UocmVzcG9uc2Uu" +
            "Y29udGVudCk7CiAgdmFyIG5hbWUgPSBPYmplY3Qua2V5cyhyZXNwb25zZS5oZWFkZXJzIHx8IHt9KS5maW5kKGZ1bmN0aW9uKGtl" +
            "eSkgeyByZXR1cm4ga2V5LnRvTG93ZXJDYXNlKCkgPT09ICdzZXQtY29va2llJzsgfSk7CiAgdmFyIGNvb2tpZXMgPSBbXTsKICBT" +
            "dHJpbmcobmFtZSA/IHJlc3BvbnNlLmhlYWRlcnNbbmFtZV0gOiAnJykucmVwbGFjZSgvKD86XnxbXG4sO11ccyopKFshIyQlJicq" +
            "Ky5eX2B8flx3LV0rKT0oW147LFxyXG5dKikvZywgZnVuY3Rpb24oXywga2V5LCB2YWx1ZSkgewogICAgaWYgKCEvXihleHBpcmVz" +
            "fG1heC1hZ2V8ZG9tYWlufHBhdGh8c2FtZXNpdGV8cHJpb3JpdHl8dmVyc2lvbikkL2kudGVzdChrZXkpKSBjb29raWVzLnB1c2go" +
            "a2V5ICsgJz0nICsgdmFsdWUpOwogICAgcmV0dXJuIF87CiAgfSk7CiAgaWYgKGRhdGEub2sgIT09IHRydWUgfHwgIWNvb2tpZXMu" +
            "bGVuZ3RoKSB0aHJvdyBFcnJvcign54ix55yL572R56uZ5rKh5pyJ5o6I5LqI5pKt5pS+6K6/6Zeu5Lya6K+dJyk7CiAgcmV0dXJu" +
            "IHJlcShqb2luVXJsKGN0eC5ob3N0LCBlbnRyeS5wYXRoKSwgeyBoZWFkZXJzOiB7IC4uLmhlYWRlcnMsIENvb2tpZTogY29va2ll" +
            "cy5qb2luKCc7ICcpIH0gfSk7Cn0KCi8vIOWQjOWQjeS9nOWTgeWFseeUqOS4gOW8oOaQnOe0ouWNoeeJh++8jOWPquacieW9k+WJ" +
            "jemAieS4reeahOW5tOS7veaciemTvuaOpeOAguWujOaVtOWIl+ihqOWcqOmhtemdouWIhuauteWPkemAgeeahCBpbml0aWFsUmVz" +
            "dWx0cyDph4zjgIIKZnVuY3Rpb24gaWthblNlYXJjaFJlc3VsdHMoaHRtbCkgewogIHZhciBjaHVua3MgPSBbXSwgcmVzdWx0cyA9" +
            "IFtdOwogIHZhciBwdXNoZXMgPSAvPHNjcmlwdFxiW14+XSo+XHMqc2VsZlwuX19uZXh0X2ZcLnB1c2hcKChbXHNcU10qPylcKVxz" +
            "Kjs/XHMqPFwvc2NyaXB0Pi9naTsKICB2YXIgbWF0Y2g7CiAgd2hpbGUgKChtYXRjaCA9IHB1c2hlcy5leGVjKGh0bWwpKSkgewog" +
            "ICAgdHJ5IHsKICAgICAgdmFyIGNodW5rID0gSlNPTi5wYXJzZShtYXRjaFsxXSk7CiAgICAgIGlmIChjaHVua1swXSA9PT0gMSAm" +
            "JiB0eXBlb2YgY2h1bmtbMV0gPT09ICdzdHJpbmcnKSBjaHVua3MucHVzaChjaHVua1sxXSk7CiAgICB9IGNhdGNoIChfKSB7IC8q" +
            "IOW/veeVpemdniBKU09OIOiEmuacrO+8jOS7jeWPr+ivu+WPluWNoeeJh+OAgiAqLyB9CiAgfQogIGNodW5rcy5qb2luKCcnKS5z" +
            "cGxpdCgnXG4nKS5mb3JFYWNoKGZ1bmN0aW9uKHJlY29yZCkgewogICAgaWYgKCFyZWNvcmQuaW5jbHVkZXMoJyJpbml0aWFsUmVz" +
            "dWx0cyInKSkgcmV0dXJuOwogICAgdHJ5IHsKICAgICAgSlNPTi5wYXJzZShyZWNvcmQucmVwbGFjZSgvXltcZGEtZl0rOi9pLCAn" +
            "JyksIGZ1bmN0aW9uKGtleSwgdmFsdWUpIHsKICAgICAgICBpZiAoa2V5ID09PSAnaW5pdGlhbFJlc3VsdHMnICYmIEFycmF5Lmlz" +
            "QXJyYXkodmFsdWUpKSB7CiAgICAgICAgICBmb3IgKHZhciByb3cgb2YgdmFsdWUpIHJlc3VsdHMucHVzaChyb3cpOwogICAgICAg" +
            "IH0KICAgICAgICByZXR1cm4gdmFsdWU7CiAgICAgIH0pOwogICAgfSBjYXRjaCAoXykgeyAvKiDlv73nlaXkuI3lrozmlbTnmoTo" +
            "rrDlvZXjgIIgKi8gfQogIH0pOwogIHJldHVybiByZXN1bHRzOwp9CgpmdW5jdGlvbiBpa2FuUG9zdGVyKGJhc2UsIHBhdGgpIHsK" +
            "ICB0cnkgeyByZXR1cm4gcGF0aCA/IGpvaW5VcmwoYmFzZSwgcGF0aCkgOiAnJzsgfSBjYXRjaCAoXykgeyByZXR1cm4gJyc7IH0K" +
            "fQoKYXN5bmMgZnVuY3Rpb24gaWthbkxpc3QoaW5wdXQsIGN0eCkgewogIHZhciByZXNwb25zZSA9IGF3YWl0IGN0eC5mZXRjaChp" +
            "bnB1dCk7CiAgdmFyIGNhcmRzID0gbmV3IE1hcCgpOwogIHZhciBiYXNlID0gcmVzcG9uc2UudXJsIHx8IGlucHV0OwogIHBkZmEo" +
            "cmVzcG9uc2UuY29udGVudCwgJ2FbaHJlZio9Ii90aXRsZS9payJdJykuZm9yRWFjaChmdW5jdGlvbihjYXJkKSB7CiAgICB2YXIg" +
            "cGF0aCA9IHBkZmgoY2FyZCwgJ2EmJmhyZWYnKTsKICAgIHZhciBtYXRjaCA9IHBhdGgubWF0Y2goL1wvdGl0bGVcLyhpa1xkKykv" +
            "KTsKICAgIGlmICghbWF0Y2ggfHwgY2FyZHMuaGFzKG1hdGNoWzFdKSkgcmV0dXJuOwogICAgdmFyIG5hbWUgPSBwZGZoKGNhcmQs" +
            "ICdpbWcmJmFsdCcpIHx8IHBkZmgoY2FyZCwgJ2EmJnRpdGxlJyk7CiAgICBpZiAoIW5hbWUpIHJldHVybjsKICAgIGlmICgvXuer" +
            "i+WNs+aSreaUvuOAii4q44CLJC8udGVzdChuYW1lKSkgbmFtZSA9IG5hbWUuc2xpY2UoNSwgLTEpOwogICAgY2FyZHMuc2V0KG1h" +
            "dGNoWzFdLCB7IHZvZF9pZDogam9pblVybChiYXNlLCBwYXRoKSwgdm9kX25hbWU6IG5hbWUsIHZvZF9waWM6IGlrYW5Qb3N0ZXIo" +
            "YmFzZSwgcGRmaChjYXJkLCAnaW1nJiZzcmMnKSkgfSk7CiAgfSk7CiAgaWYgKGN0eC5rZXl3b3JkKSB7CiAgICBmb3IgKHZhciBy" +
            "b3cgb2YgaWthblNlYXJjaFJlc3VsdHMocmVzcG9uc2UuY29udGVudCkpIHsKICAgICAgaWYgKCFyb3cgfHwgIS9eaWtcZCskLy50" +
            "ZXN0KHJvdy52b2RfaWQpIHx8IHR5cGVvZiByb3cudm9kX25hbWUgIT09ICdzdHJpbmcnIHx8ICFyb3cudm9kX25hbWUudHJpbSgp" +
            "KSBjb250aW51ZTsKICAgICAgdmFyIGNhcmQgPSBjYXJkcy5nZXQocm93LnZvZF9pZCkgfHwgeyB2b2RfaWQ6IGN0eC5ob3N0ICsg" +
            "Jy90aXRsZS8nICsgcm93LnZvZF9pZCwgdm9kX25hbWU6IHJvdy52b2RfbmFtZS50cmltKCkgfTsKICAgICAgY2FyZC52b2RfcGlj" +
            "ID0gY2FyZC52b2RfcGljIHx8IGlrYW5Qb3N0ZXIoYmFzZSwgcm93LnZvZF9waWMpOwogICAgICBjYXJkLnZvZF95ZWFyID0gcm93" +
            "LnZvZF95ZWFyOwogICAgICBjYXJkLnR5cGVfbmFtZSA9IHJvdy50eXBlX25hbWU7CiAgICAgIGNhcmRzLnNldChyb3cudm9kX2lk" +
            "LCBjYXJkKTsKICAgIH0KICB9CiAgcmV0dXJuIHsgcGFnZTogY3R4LnBhZ2UsIHBhZ2Vjb3VudDogY3R4LnBhZ2UsIGxpc3Q6IEFy" +
            "cmF5LmZyb20oY2FyZHMudmFsdWVzKCkpIH07Cn0KCmZ1bmN0aW9uIGlrYW5NZXRhZGF0YShodG1sKSB7CiAgdmFyIHJlc3VsdCA9" +
            "IHt9OwogIHBkZmEoaHRtbCwgJ3NjcmlwdFt0eXBlPSJhcHBsaWNhdGlvbi9sZCtqc29uIl0nKS5zb21lKGZ1bmN0aW9uKHNjcmlw" +
            "dCkgewogICAgdHJ5IHsKICAgICAgdmFyIGRhdGEgPSBKU09OLnBhcnNlKHBkZmgoc2NyaXB0LCAnc2NyaXB0JiZUZXh0JykpOwog" +
            "ICAgICB2YXIgcm93cyA9IEFycmF5LmlzQXJyYXkoZGF0YSkgPyBkYXRhIDogZGF0YVsnQGdyYXBoJ10gfHwgW2RhdGFdOwogICAg" +
            "ICByZXN1bHQgPSByb3dzLmZpbmQoZnVuY3Rpb24ocm93KSB7IHJldHVybiByb3cgJiYgL14oTW92aWV8VFZTZXJpZXMpJC8udGVz" +
            "dChyb3dbJ0B0eXBlJ10pOyB9KSB8fCB7fTsKICAgICAgcmV0dXJuIEJvb2xlYW4ocmVzdWx0Lm5hbWUpOwogICAgfSBjYXRjaCAo" +
            "XykgeyByZXR1cm4gZmFsc2U7IH0KICB9KTsKICByZXR1cm4gcmVzdWx0Owp9Cg==",
        "dongpiandi":
            "Ly8gUGFuZGEgRFJQWSDljZXnq5nnpLrkvovvvJrmh4LniYfluJ3vvIjku4Xlrpjmlrnnur/ot6/vvInjgIIKLy8g5o6l5Y+j6Lev" +
            "5b6E5LiOIEhNQUMtU0hBMjU2IOetvuWQjeaWueW8j+WPguiAgyBodHRwczovL2dpdGh1Yi5jb20vcWlzdC90dmJveC9ibG9iL21h" +
            "c3Rlci9weS/mh4LniYfluJ0ucHkKdmFyIHJ1bGUgPSB7CiAgdGl0bGU6ICfmh4LniYfluJ0nLAogIGhvc3Q6ICdodHRwczovL2Rv" +
            "bmdwaWFuOS5jb20nLAogIGhlYWRlcnM6IHsKICAgICdVc2VyLUFnZW50JzogJ01vemlsbGEvNS4wIChXaW5kb3dzIE5UIDEwLjA7" +
            "IFdpbjY0OyB4NjQpIEFwcGxlV2ViS2l0LzUzNy4zNiAoS0hUTUwsIGxpa2UgR2Vja28pIENocm9tZS8xMjAuMC4wLjAgU2FmYXJp" +
            "LzUzNy4zNicsCiAgICAnQWNjZXB0JzogJ2FwcGxpY2F0aW9uL2pzb24nLAogICAgJ0FjY2VwdC1MYW5ndWFnZSc6ICd6aC1DTix6" +
            "aDtxPTAuOScsCiAgfSwKICBjbGFzc19uYW1lOiAn55S15b2xJueUteinhuWJpybliqjmvKsm57u86Im6JuefreWJpycsCiAgY2xh" +
            "c3NfdXJsOiAnbW92aWUmc2VyaWVzJmFuaW1lJnZhcmlldHkmc2hvcnRfZHJhbWEnLAogIGhvbWVVcmw6ICcvdjEvYnJvd3NlL2Nh" +
            "dGFsb2c/a2luZD1tb3ZpZSZwYWdlPTEmbGltaXQ9MjQnLAogIHVybDogJy92MS9icm93c2UvY2F0YWxvZz9raW5kPWZ5Y2xhc3Mm" +
            "cGFnZT1meXBhZ2UmbGltaXQ9MjQnLAogIHNlYXJjaFVybDogJy92MS9icm93c2UvY2F0YWxvZz9xPSoqJnBhZ2U9ZnlwYWdlJmxp" +
            "bWl0PTI0JywKICDmjqjojZA6IGRwZENhdGFsb2csCiAg5LiA57qnOiBkcGRDYXRhbG9nLAogIOaQnOe0ojogZHBkQ2F0YWxvZywK" +
            "CiAg5LqM57qnOiBhc3luYyBmdW5jdGlvbihpbnB1dCwgY3R4KSB7CiAgICB2YXIgdmlkID0gU3RyaW5nKGN0eC5pZCB8fCBpbnB1" +
            "dCB8fCAnJykudHJpbSgpOwogICAgaWYgKCF2aWQpIHRocm93IEVycm9yKCfmh4LniYfluJ3lvbHniYfmoIfor4bml6DmlYgnKTsK" +
            "ICAgIHZhciBlbmNvZGVkSWQgPSBlbmNvZGVVUklDb21wb25lbnQodmlkKTsKICAgIHZhciBkZXRhaWwgPSBhd2FpdCBkcGRTaWdu" +
            "ZWRKc29uKGN0eCwgJ0dFVCcsICcvdjEvY2F0YWxvZy8nICsgZW5jb2RlZElkICsgJy9kZXRhaWwnKTsKICAgIGlmICghZGV0YWls" +
            "KSB0aHJvdyBFcnJvcign5oeC54mH5bid5pyq6L+U5Zue5b2x54mH6K+m5oOFJyk7CiAgICB2YXIgZXBpc29kZXMgPSBhd2FpdCBk" +
            "cGRFcGlzb2RlcyhjdHgsIGVuY29kZWRJZCk7CiAgICB2YXIgcGxheVVybHMgPSBbXTsKICAgIGZvciAodmFyIGkgPSAwOyBpIDwg" +
            "ZXBpc29kZXMubGVuZ3RoOyBpKyspIHsKICAgICAgdmFyIGVwID0gZXBpc29kZXNbaV07CiAgICAgIHZhciB0b2tlbiA9IFN0cmlu" +
            "ZyhlcC50b2tlbiB8fCBlcC5pZCB8fCAnJykudHJpbSgpOwogICAgICBpZiAoIXRva2VuKSBjb250aW51ZTsKICAgICAgdmFyIGxh" +
            "YmVsID0gZHBkQ2xlYW4oZXAudGl0bGUgfHwgZXAuZGlzcGxheV9uYW1lIHx8IGVwLmtleSB8fCAoJ+esrCcgKyAoaSArIDEpICsg" +
            "J+mbhicpKTsKICAgICAgcGxheVVybHMucHVzaChsYWJlbCArICckJyArIHRva2VuKTsKICAgIH0KICAgIHZhciBraW5kID0gU3Ry" +
            "aW5nKGRldGFpbC5jb250ZW50X2tpbmQgfHwgJycpOwogICAgdmFyIGdlbnJlcyA9IEFycmF5LmlzQXJyYXkoZGV0YWlsLmdlbnJl" +
            "cykgPyBkZXRhaWwuZ2VucmVzIDogW107CiAgICB2YXIgYWN0b3JzID0gQXJyYXkuaXNBcnJheShkZXRhaWwuYWN0b3JzKSA/IGRl" +
            "dGFpbC5hY3RvcnMuc2xpY2UoMCwgOCkuZmlsdGVyKEJvb2xlYW4pIDogW107CiAgICB2YXIgZGlyZWN0b3JzID0gQXJyYXkuaXNB" +
            "cnJheShkZXRhaWwuZGlyZWN0b3JzKSA/IGRldGFpbC5kaXJlY3RvcnMuZmlsdGVyKEJvb2xlYW4pIDogW107CiAgICByZXR1cm4g" +
            "ewogICAgICB2b2RfaWQ6IHZpZCwKICAgICAgdm9kX25hbWU6IFN0cmluZyhkZXRhaWwudGl0bGUgfHwgJycpLAogICAgICB2b2Rf" +
            "cGljOiBTdHJpbmcoZGV0YWlsLnBvc3Rlcl91cmwgfHwgJycpLAogICAgICB0eXBlX25hbWU6IERQRF9LSU5EX05BTUVTW2tpbmRd" +
            "IHx8IChnZW5yZXNbMF0gPyBTdHJpbmcoZ2VucmVzWzBdKSA6IGtpbmQpLAogICAgICB2b2RfeWVhcjogZGV0YWlsLnllYXIgPyBT" +
            "dHJpbmcoZGV0YWlsLnllYXIpIDogJycsCiAgICAgIHZvZF9hcmVhOiBTdHJpbmcoZGV0YWlsLmFyZWEgfHwgJycpLAogICAgICB2" +
            "b2RfYWN0b3I6IGFjdG9ycy5qb2luKCcgLyAnKSwKICAgICAgdm9kX2RpcmVjdG9yOiBkaXJlY3RvcnMuam9pbignIC8gJyksCiAg" +
            "ICAgIHZvZF9jb250ZW50OiBTdHJpbmcoZGV0YWlsLmRlc2NyaXB0aW9uIHx8ICcnKSwKICAgICAgdm9kX3JlbWFya3M6IFN0cmlu" +
            "ZyhkZXRhaWwucmVtYXJrcyB8fCBkZXRhaWwuZXBpc29kZV9wcm9ncmVzc190ZXh0IHx8ICcnKSwKICAgICAgdm9kX3BsYXlfZnJv" +
            "bTogcGxheVVybHMubGVuZ3RoID8gJ+aHgueJh+W4neWumOaWuScgOiAnJywKICAgICAgdm9kX3BsYXlfdXJsOiBwbGF5VXJscy5q" +
            "b2luKCcjJyksCiAgICB9OwogIH0sCgogIGxhenk6IGFzeW5jIGZ1bmN0aW9uKGlucHV0LCBjdHgpIHsKICAgIHZhciB0b2tlbiA9" +
            "IFN0cmluZyhpbnB1dCB8fCAnJykudHJpbSgpOwogICAgaWYgKCF0b2tlbikgdGhyb3cgRXJyb3IoJ+aHgueJh+W4neaSreaUvuag" +
            "h+ivhuaXoOaViCcpOwogICAgdmFyIGRhdGEgPSBhd2FpdCBkcGRTaWduZWRKc29uKGN0eCwgJ0dFVCcsICcvdjEvcGxheWJhY2sv" +
            "cmVzb2x2ZS8nICsgZW5jb2RlVVJJQ29tcG9uZW50KHRva2VuKSArICc/dmlldz1jb21wYWN0Jyk7CiAgICB2YXIgb3B0aW9ucyA9" +
            "IEFycmF5LmlzQXJyYXkoZGF0YSAmJiBkYXRhLmxpbmVfb3B0aW9ucykgPyBkYXRhLmxpbmVfb3B0aW9ucyA6IFtdOwogICAgdmFy" +
            "IG9mZmljaWFscyA9IG9wdGlvbnMuZmlsdGVyKGRwZElzT2ZmaWNpYWwpLnNvcnQoZnVuY3Rpb24obGVmdCwgcmlnaHQpIHsKICAg" +
            "ICAgdmFyIHNlbCA9IChyaWdodC5zZWxlY3RlZCA/IDEgOiAwKSAtIChsZWZ0LnNlbGVjdGVkID8gMSA6IDApOwogICAgICBpZiAo" +
            "c2VsICE9PSAwKSByZXR1cm4gc2VsOwogICAgICB2YXIgcHJpbyA9IChyaWdodC5kZWZhdWx0X3ByaW9yaXR5ID8gMSA6IDApIC0g" +
            "KGxlZnQuZGVmYXVsdF9wcmlvcml0eSA/IDEgOiAwKTsKICAgICAgaWYgKHByaW8gIT09IDApIHJldHVybiBwcmlvOwogICAgICBy" +
            "ZXR1cm4gKE51bWJlcihyaWdodC5wcmVmZXJlbmNlX3dlaWdodCkgfHwgMCkgLSAoTnVtYmVyKGxlZnQucHJlZmVyZW5jZV93ZWln" +
            "aHQpIHx8IDApOwogICAgfSk7CiAgICBpZiAoIW9mZmljaWFscy5sZW5ndGgpIHRocm93IEVycm9yKCfmh4LniYfluJ3mmoLml6Dl" +
            "j6/nlKjnmoTlrpjmlrnnur/ot68nKTsKICAgIHZhciBiYXNlSGVhZGVyID0gewogICAgICAnVXNlci1BZ2VudCc6IChjdHguaGVh" +
            "ZGVycyAmJiBjdHguaGVhZGVyc1snVXNlci1BZ2VudCddKSB8fCBydWxlLmhlYWRlcnNbJ1VzZXItQWdlbnQnXSwKICAgICAgJ1Jl" +
            "ZmVyZXInOiBkcGRIb3N0KGN0eCkgKyAnLycsCiAgICB9OwogICAgdmFyIGxhc3RFcnJvciA9IG51bGw7CiAgICBmb3IgKHZhciBp" +
            "ID0gMDsgaSA8IG9mZmljaWFscy5sZW5ndGg7IGkrKykgewogICAgICB2YXIgb3B0aW9uID0gb2ZmaWNpYWxzW2ldOwogICAgICB2" +
            "YXIgZGlyZWN0VXJsID0gU3RyaW5nKG9wdGlvbi51cmwgfHwgJycpLnRyaW0oKTsKICAgICAgaWYgKG9wdGlvbi5yZXNvbHZlZCAm" +
            "JiAvXmh0dHBzPzpcL1wvL2kudGVzdChkaXJlY3RVcmwpKSB7CiAgICAgICAgdmFyIGRpcmVjdFR5cGUgPSBkcGRNZWRpYVR5cGUo" +
            "ZGlyZWN0VXJsLCBvcHRpb24udXJsX2tpbmQpOwogICAgICAgIGlmIChkaXJlY3RUeXBlKSB7CiAgICAgICAgICByZXR1cm4gewog" +
            "ICAgICAgICAgICBwYXJzZTogMCwKICAgICAgICAgICAgdXJsOiBkaXJlY3RVcmwsCiAgICAgICAgICAgIHR5cGU6IGRpcmVjdFR5" +
            "cGUsCiAgICAgICAgICAgIGhlYWRlcjogZHBkTWVkaWFIZWFkZXJzKGJhc2VIZWFkZXIsIG9wdGlvbi5oZWFkZXJzIHx8IG9wdGlv" +
            "bi5oZWFkZXIpLAogICAgICAgICAgfTsKICAgICAgICB9CiAgICAgIH0KICAgICAgdmFyIHRpY2tldCA9IGRwZFRpY2tldChvcHRp" +
            "b24pOwogICAgICBpZiAoIXRpY2tldCkgY29udGludWU7CiAgICAgIHZhciByZXNvbHZlZDsKICAgICAgdHJ5IHsKICAgICAgICBy" +
            "ZXNvbHZlZCA9IGF3YWl0IGRwZFJlc29sdmVMaW5lKGN0eCwgdGlja2V0KTsKICAgICAgfSBjYXRjaCAoZXJyKSB7CiAgICAgICAg" +
            "bGFzdEVycm9yID0gZXJyOwogICAgICAgIGNvbnRpbnVlOwogICAgICB9CiAgICAgIHZhciBsaW5lID0gcmVzb2x2ZWQgJiYgcmVz" +
            "b2x2ZWQubGluZTsKICAgICAgdmFyIG1lZGlhVXJsID0gU3RyaW5nKChsaW5lICYmIGxpbmUudXJsKSB8fCAnJykudHJpbSgpOwog" +
            "ICAgICBpZiAoIS9eaHR0cHM/OlwvXC8vaS50ZXN0KG1lZGlhVXJsKSkgY29udGludWU7CiAgICAgIHJldHVybiB7CiAgICAgICAg" +
            "cGFyc2U6IDAsCiAgICAgICAgdXJsOiBtZWRpYVVybCwKICAgICAgICB0eXBlOiBkcGRNZWRpYVR5cGUobWVkaWFVcmwsIGxpbmUu" +
            "dXJsX2tpbmQpIHx8ICdtcDQnLAogICAgICAgIGhlYWRlcjogZHBkTWVkaWFIZWFkZXJzKGJhc2VIZWFkZXIsIGxpbmUuaGVhZGVy" +
            "cyB8fCBsaW5lLmhlYWRlciksCiAgICAgIH07CiAgICB9CiAgICB0aHJvdyBsYXN0RXJyb3IgfHwgRXJyb3IoJ+aHgueJh+W4neWu" +
            "mOaWuee6v+i3r+aaguaXtuS4jeWPr+eUqCcpOwogIH0sCn07Cgp2YXIgRFBEX1NJR05fS0VZID0gJzhiOWE5MDhhMDVlYWM2NDBl" +
            "MWVlMDZmNTJhY2FhNzQxYmZlNGJhOWUwMDRlZWZmZGJlYjYzNWU1MzJlMDY2NjYnOwp2YXIgZHBkU2Vzc2lvbkNvb2tpZSA9ICcn" +
            "Owp2YXIgRFBEX0tJTkRfTkFNRVMgPSB7CiAgbW92aWU6ICfnlLXlvbEnLAogIHNlcmllczogJ+eUteinhuWJpycsCiAgYW5pbWU6" +
            "ICfliqjmvKsnLAogIHZhcmlldHk6ICfnu7zoibonLAogIHNob3J0X2RyYW1hOiAn55+t5YmnJywKfTsKCmZ1bmN0aW9uIGRwZEhv" +
            "c3QoY3R4KSB7CiAgcmV0dXJuIFN0cmluZygoY3R4ICYmIGN0eC5ob3N0KSB8fCBydWxlLmhvc3QpLnJlcGxhY2UoL1wvKyQvLCAn" +
            "Jyk7Cn0KCmZ1bmN0aW9uIGRwZEhvc3ROYW1lKGhvc3QpIHsKICByZXR1cm4gaG9zdC5yZXBsYWNlKC9eaHR0cHM/OlwvXC8vaSwg" +
            "JycpLnJlcGxhY2UoL1wvLiokLywgJycpOwp9CgpmdW5jdGlvbiBkcGRGdWxsUGF0aChpbnB1dCwgaG9zdCkgewogIHZhciByYXcg" +
            "PSBTdHJpbmcoaW5wdXQgfHwgJycpOwogIGlmIChyYXcuc3RhcnRzV2l0aChob3N0ICsgJy8nKSkgcmV0dXJuIHJhdy5zbGljZSho" +
            "b3N0Lmxlbmd0aCk7CiAgdmFyIG1hdGNoID0gcmF3Lm1hdGNoKC9eaHR0cHM/OlwvXC9bXi9dKyhcLy4qKSQvaSk7CiAgaWYgKG1h" +
            "dGNoKSByZXR1cm4gbWF0Y2hbMV07CiAgcmV0dXJuIHJhdy5zdGFydHNXaXRoKCcvJykgPyByYXcgOiAnLycgKyByYXc7Cn0KCmZ1" +
            "bmN0aW9uIGRwZE5vbmNlKCkgewogIHZhciBoZXggPSAnMDEyMzQ1Njc4OWFiY2RlZic7CiAgdmFyIG91dCA9ICcnOwogIGZvciAo" +
            "dmFyIGkgPSAwOyBpIDwgMzI7IGkrKykgb3V0ICs9IGhleC5jaGFyQXQoTWF0aC5mbG9vcihNYXRoLnJhbmRvbSgpICogMTYpKTsK" +
            "ICByZXR1cm4gb3V0Owp9CgpmdW5jdGlvbiBkcGRDbGVhbih2YWx1ZSkgewogIHJldHVybiBTdHJpbmcodmFsdWUgfHwgJycpLnJl" +
            "cGxhY2UoL1skI10vZywgJyAnKS50cmltKCk7Cn0KCmZ1bmN0aW9uIGRwZElzT2ZmaWNpYWwob3B0aW9uKSB7CiAgaWYgKCFvcHRp" +
            "b24gfHwgdHlwZW9mIG9wdGlvbiAhPT0gJ29iamVjdCcpIHJldHVybiBmYWxzZTsKICBpZiAob3B0aW9uLnJlc29sdmVfbW9kZSA9" +
            "PT0gJ3BhcnNlJyB8fCBvcHRpb24uZGVmYXVsdF9wcmlvcml0eSA9PT0gdHJ1ZSkgcmV0dXJuIHRydWU7CiAgdmFyIHRleHQgPSBT" +
            "dHJpbmcob3B0aW9uLmxhYmVsIHx8ICcnKSArICcgJyArIFN0cmluZyhvcHRpb24uZGlzcGxheV9sYWJlbCB8fCAnJykgKyAnICcg" +
            "KyBTdHJpbmcob3B0aW9uLnByb3ZpZGVyX25hbWUgfHwgJycpOwogIHJldHVybiAv5a6Y5pa5Ly50ZXN0KHRleHQpOwp9CgpmdW5j" +
            "dGlvbiBkcGRUaWNrZXQob3B0aW9uKSB7CiAgdmFyIHRpY2tldCA9IFN0cmluZyhvcHRpb24ucmVzb2x2ZV90aWNrZXQgfHwgJycp" +
            "LnRyaW0oKTsKICBpZiAodGlja2V0KSByZXR1cm4gdGlja2V0OwogIHZhciByYXdVcmwgPSBTdHJpbmcob3B0aW9uLnVybCB8fCAn" +
            "JykudHJpbSgpOwogIGlmIChyYXdVcmwuc3RhcnRzV2l0aCgncmVzb2x2ZTovLycpKSByZXR1cm4gcmF3VXJsLnNsaWNlKDEwKS50" +
            "cmltKCk7CiAgaWYgKG9wdGlvbi51cmxfa2luZCA9PT0gJ3Jlc29sdmVfdGlja2V0JykgcmV0dXJuIHJhd1VybDsKICByZXR1cm4g" +
            "Jyc7Cn0KCmZ1bmN0aW9uIGRwZE1lZGlhVHlwZSh1cmwsIGtpbmQpIHsKICB2YXIgbG93ZXJLaW5kID0gU3RyaW5nKGtpbmQgfHwg" +
            "JycpLnRvTG93ZXJDYXNlKCk7CiAgaWYgKGxvd2VyS2luZCA9PT0gJ20zdTgnIHx8IGxvd2VyS2luZCA9PT0gJ2hscycpIHJldHVy" +
            "biAnaGxzJzsKICBpZiAobG93ZXJLaW5kID09PSAnbXA0JykgcmV0dXJuICdtcDQnOwogIHZhciBwYXRoID0gU3RyaW5nKHVybCB8" +
            "fCAnJykuc3BsaXQoL1s/I10vKVswXS50b0xvd2VyQ2FzZSgpOwogIGlmIChwYXRoLmVuZHNXaXRoKCcubTN1OCcpKSByZXR1cm4g" +
            "J2hscyc7CiAgaWYgKHBhdGguZW5kc1dpdGgoJy5tcDQnKSkgcmV0dXJuICdtcDQnOwogIHJldHVybiAnJzsKfQoKZnVuY3Rpb24g" +
            "ZHBkTWVkaWFIZWFkZXJzKGJhc2UsIGV4dHJhKSB7CiAgdmFyIG1lcmdlZCA9IHt9OwogIHZhciBrZXk7CiAgZm9yIChrZXkgaW4g" +
            "YmFzZSkgewogICAgaWYgKE9iamVjdC5wcm90b3R5cGUuaGFzT3duUHJvcGVydHkuY2FsbChiYXNlLCBrZXkpICYmIGJhc2Vba2V5" +
            "XSkgbWVyZ2VkW2tleV0gPSBiYXNlW2tleV07CiAgfQogIGlmIChleHRyYSAmJiB0eXBlb2YgZXh0cmEgPT09ICdvYmplY3QnKSB7" +
            "CiAgICBmb3IgKGtleSBpbiBleHRyYSkgewogICAgICBpZiAoT2JqZWN0LnByb3RvdHlwZS5oYXNPd25Qcm9wZXJ0eS5jYWxsKGV4" +
            "dHJhLCBrZXkpICYmIGV4dHJhW2tleV0pIG1lcmdlZFtrZXldID0gU3RyaW5nKGV4dHJhW2tleV0pOwogICAgfQogIH0KICByZXR1" +
            "cm4gbWVyZ2VkOwp9Cgphc3luYyBmdW5jdGlvbiBkcGRTaWduZWRSZXF1ZXN0KGN0eCwgbWV0aG9kLCBmdWxsUGF0aCwgYm9keSwg" +
            "ZXh0cmFIZWFkZXJzKSB7CiAgdmFyIGhvc3QgPSBkcGRIb3N0KGN0eCk7CiAgdmFyIHZlcmIgPSBTdHJpbmcobWV0aG9kIHx8ICdH" +
            "RVQnKS50b1VwcGVyQ2FzZSgpOwogIHZhciBwYXlsb2FkID0gYm9keSA9PT0gdW5kZWZpbmVkID8gdW5kZWZpbmVkIDogSlNPTi5z" +
            "dHJpbmdpZnkoYm9keSk7CiAgdmFyIHRzID0gU3RyaW5nKERhdGUubm93KCkpOwogIHZhciBub25jZSA9IGRwZE5vbmNlKCk7CiAg" +
            "dmFyIG1lc3NhZ2UgPSB2ZXJiICsgJ1xuJyArIGZ1bGxQYXRoICsgJ1xuJyArIHRzICsgJ1xuJyArIG5vbmNlOwogIHZhciBzaWdu" +
            "YXR1cmUgPSBDcnlwdG9KUy5IbWFjU0hBMjU2KG1lc3NhZ2UsIERQRF9TSUdOX0tFWSkudG9TdHJpbmcoQ3J5cHRvSlMuZW5jLkhl" +
            "eCk7CiAgdmFyIGhlYWRlcnMgPSB7CiAgICAnVXNlci1BZ2VudCc6IChjdHggJiYgY3R4LmhlYWRlcnMgJiYgY3R4LmhlYWRlcnNb" +
            "J1VzZXItQWdlbnQnXSkgfHwgcnVsZS5oZWFkZXJzWydVc2VyLUFnZW50J10sCiAgICAnQWNjZXB0JzogJ2FwcGxpY2F0aW9uL2pz" +
            "b24nLAogICAgJ0FjY2VwdC1MYW5ndWFnZSc6ICd6aC1DTix6aDtxPTAuOScsCiAgICAnT3JpZ2luJzogaG9zdCwKICAgICdSZWZl" +
            "cmVyJzogaG9zdCArICcvJywKICAgICdYLUFJLU1vdmllLVNpdGUtSG9zdCc6IGRwZEhvc3ROYW1lKGhvc3QpLAogICAgJ3gtYWkt" +
            "bW92aWUtdGltZXN0YW1wJzogdHMsCiAgICAneC1haS1tb3ZpZS1ub25jZSc6IG5vbmNlLAogICAgJ3gtYWktbW92aWUtc2lnbmF0" +
            "dXJlJzogc2lnbmF0dXJlLAogIH07CiAgaWYgKGV4dHJhSGVhZGVycyAmJiB0eXBlb2YgZXh0cmFIZWFkZXJzID09PSAnb2JqZWN0" +
            "JykgewogICAgZm9yICh2YXIga2V5IGluIGV4dHJhSGVhZGVycykgewogICAgICBpZiAoT2JqZWN0LnByb3RvdHlwZS5oYXNPd25Q" +
            "cm9wZXJ0eS5jYWxsKGV4dHJhSGVhZGVycywga2V5KSAmJiBleHRyYUhlYWRlcnNba2V5XSkgewogICAgICAgIGhlYWRlcnNba2V5" +
            "XSA9IFN0cmluZyhleHRyYUhlYWRlcnNba2V5XSk7CiAgICAgIH0KICAgIH0KICB9CiAgdmFyIG9wdGlvbnMgPSB7IG1ldGhvZDog" +
            "dmVyYiwgaGVhZGVyczogaGVhZGVycyB9OwogIGlmIChwYXlsb2FkICE9PSB1bmRlZmluZWQpIHsKICAgIGhlYWRlcnNbJ0NvbnRl" +
            "bnQtVHlwZSddID0gJ2FwcGxpY2F0aW9uL2pzb24nOwogICAgb3B0aW9ucy5ib2R5ID0gcGF5bG9hZDsKICB9CiAgcmV0dXJuIHJl" +
            "cShob3N0ICsgZnVsbFBhdGgsIG9wdGlvbnMpOwp9CgpmdW5jdGlvbiBkcGRFeHRyYWN0Q29va2llcyhyZXNwb25zZSkgewogIHZh" +
            "ciBoZWFkZXJzID0gKHJlc3BvbnNlICYmIHJlc3BvbnNlLmhlYWRlcnMpIHx8IHt9OwogIHZhciBoZWFkZXJLZXkgPSBPYmplY3Qu" +
            "a2V5cyhoZWFkZXJzKS5maW5kKGZ1bmN0aW9uKGtleSkgeyByZXR1cm4ga2V5LnRvTG93ZXJDYXNlKCkgPT09ICdzZXQtY29va2ll" +
            "JzsgfSk7CiAgdmFyIHJhdyA9IGhlYWRlcktleSA/IGhlYWRlcnNbaGVhZGVyS2V5XSA6ICcnOwogIHZhciB0ZXh0ID0gQXJyYXku" +
            "aXNBcnJheShyYXcpID8gcmF3LmpvaW4oJ1xuJykgOiBTdHJpbmcocmF3IHx8ICcnKTsKICB2YXIgamFyID0ge307CiAgdGV4dC5y" +
            "ZXBsYWNlKC8oPzpefFtcbiw7XVxzKikoWyEjJCUmJyorLl5fYHx+XHctXSspPShbXjssXHJcbl0qKS9nLCBmdW5jdGlvbihfLCBu" +
            "YW1lLCB2YWx1ZSkgewogICAgaWYgKC9eKGV4cGlyZXN8bWF4LWFnZXxkb21haW58cGF0aHxzYW1lc2l0ZXxwcmlvcml0eXx2ZXJz" +
            "aW9uKSQvaS50ZXN0KG5hbWUpKSByZXR1cm4gXzsKICAgIHZhciB0cmltbWVkID0gU3RyaW5nKHZhbHVlIHx8ICcnKS50cmltKCk7" +
            "CiAgICBpZiAodHJpbW1lZCkgamFyW25hbWVdID0gdHJpbW1lZDsKICAgIHJldHVybiBfOwogIH0pOwogIHJldHVybiBPYmplY3Qu" +
            "a2V5cyhqYXIpLm1hcChmdW5jdGlvbihuYW1lKSB7IHJldHVybiBuYW1lICsgJz0nICsgamFyW25hbWVdOyB9KS5qb2luKCc7ICcp" +
            "Owp9Cgphc3luYyBmdW5jdGlvbiBkcGRFbnN1cmVTZXNzaW9uKGN0eCwgZm9yY2VSZWZyZXNoKSB7CiAgaWYgKGRwZFNlc3Npb25D" +
            "b29raWUgJiYgIWZvcmNlUmVmcmVzaCkgcmV0dXJuIGRwZFNlc3Npb25Db29raWU7CiAgdmFyIHJlc3BvbnNlID0gYXdhaXQgZHBk" +
            "U2lnbmVkUmVxdWVzdChjdHgsICdQT1NUJywgJy92MS91c2Vycy9hbm9ueW1vdXMnLCB7IGFub255bW91c19pZDogJ2Fub25fJyAr" +
            "IGRwZE5vbmNlKCkuc2xpY2UoMCwgMjQpIH0pOwogIGlmICghcmVzcG9uc2UgfHwgcmVzcG9uc2UuY29kZSA8IDIwMCB8fCByZXNw" +
            "b25zZS5jb2RlID49IDMwMCkgewogICAgdGhyb3cgRXJyb3IoJ+aHgueJh+W4neiuv+WuouS8muivneiOt+WPluWksei0pe+8iEhU" +
            "VFAgJyArIChyZXNwb25zZSA/IHJlc3BvbnNlLmNvZGUgOiAwKSArICfvvIknKTsKICB9CiAgdmFyIGNvb2tpZSA9IGRwZEV4dHJh" +
            "Y3RDb29raWVzKHJlc3BvbnNlKTsKICBpZiAoIWNvb2tpZSkgdGhyb3cgRXJyb3IoJ+aHgueJh+W4neacqui/lOWbnuiuv+WuouS8" +
            "muivnScpOwogIGRwZFNlc3Npb25Db29raWUgPSBjb29raWU7CiAgcmV0dXJuIGRwZFNlc3Npb25Db29raWU7Cn0KCmFzeW5jIGZ1" +
            "bmN0aW9uIGRwZFJlc29sdmVMaW5lKGN0eCwgdGlja2V0KSB7CiAgdmFyIGNvb2tpZSA9IGRwZFNlc3Npb25Db29raWU7CiAgZm9y" +
            "ICh2YXIgYXR0ZW1wdCA9IDA7IGF0dGVtcHQgPCAyOyBhdHRlbXB0KyspIHsKICAgIHZhciByZXNwb25zZSA9IGF3YWl0IGRwZFNp" +
            "Z25lZFJlcXVlc3QoCiAgICAgIGN0eCwKICAgICAgJ1BPU1QnLAogICAgICAnL3YxL3BsYXliYWNrL3Jlc29sdmUtbGluZT92aWV3" +
            "PWNvbXBhY3QnLAogICAgICB7IHRpY2tldDogdGlja2V0IH0sCiAgICAgIGNvb2tpZSA/IHsgQ29va2llOiBjb29raWUgfSA6IHVu" +
            "ZGVmaW5lZAogICAgKTsKICAgIGlmIChyZXNwb25zZSAmJiByZXNwb25zZS5jb2RlID49IDIwMCAmJiByZXNwb25zZS5jb2RlIDwg" +
            "MzAwKSB7CiAgICAgIHJldHVybiBKU09OLnBhcnNlKHJlc3BvbnNlLmNvbnRlbnQpOwogICAgfQogICAgaWYgKHJlc3BvbnNlICYm" +
            "IChyZXNwb25zZS5jb2RlID09PSA0MDEgfHwgcmVzcG9uc2UuY29kZSA9PT0gNDAzKSAmJiBhdHRlbXB0ID09PSAwKSB7CiAgICAg" +
            "IGNvb2tpZSA9IGF3YWl0IGRwZEVuc3VyZVNlc3Npb24oY3R4LCB0cnVlKTsKICAgICAgY29udGludWU7CiAgICB9CiAgICB0aHJv" +
            "dyBFcnJvcign5oeC54mH5bid5a6Y5pa557q/6Lev6Kej5p6Q5aSx6LSl77yISFRUUCAnICsgKHJlc3BvbnNlID8gcmVzcG9uc2Uu" +
            "Y29kZSA6IDApICsgJ++8iScpOwogIH0KICB0aHJvdyBFcnJvcign5oeC54mH5bid5a6Y5pa557q/6Lev6Kej5p6Q5aSx6LSlJyk7" +
            "Cn0KCmFzeW5jIGZ1bmN0aW9uIGRwZFNpZ25lZEpzb24oY3R4LCBtZXRob2QsIGZ1bGxQYXRoLCBib2R5KSB7CiAgdmFyIGxhc3RF" +
            "cnJvciA9IG51bGw7CiAgZm9yICh2YXIgYXR0ZW1wdCA9IDA7IGF0dGVtcHQgPCAyOyBhdHRlbXB0KyspIHsKICAgIHZhciByZXNw" +
            "b25zZSA9IGF3YWl0IGRwZFNpZ25lZFJlcXVlc3QoY3R4LCBtZXRob2QsIGZ1bGxQYXRoLCBib2R5KTsKICAgIGlmIChyZXNwb25z" +
            "ZSAmJiByZXNwb25zZS5jb2RlID49IDIwMCAmJiByZXNwb25zZS5jb2RlIDwgMzAwKSB7CiAgICAgIHRyeSB7CiAgICAgICAgdmFy" +
            "IHBhcnNlZCA9IEpTT04ucGFyc2UocmVzcG9uc2UuY29udGVudCk7CiAgICAgICAgaWYgKHBhcnNlZCAhPT0gbnVsbCAmJiBwYXJz" +
            "ZWQgIT09IHVuZGVmaW5lZCkgcmV0dXJuIHBhcnNlZDsKICAgICAgfSBjYXRjaCAoZXJyKSB7CiAgICAgICAgbGFzdEVycm9yID0g" +
            "ZXJyOwogICAgICB9CiAgICB9IGVsc2UgewogICAgICBsYXN0RXJyb3IgPSBFcnJvcign5oeC54mH5bid5o6l5Y+j6K+35rGC5aSx" +
            "6LSl77yISFRUUCAnICsgKHJlc3BvbnNlID8gcmVzcG9uc2UuY29kZSA6IDApICsgJ++8iScpOwogICAgfQogIH0KICB0aHJvdyBs" +
            "YXN0RXJyb3IgfHwgRXJyb3IoJ+aHgueJh+W4neaOpeWPo+ivt+axguWksei0pScpOwp9Cgphc3luYyBmdW5jdGlvbiBkcGRDYXRh" +
            "bG9nKGlucHV0LCBjdHgpIHsKICB2YXIgaG9zdCA9IGRwZEhvc3QoY3R4KTsKICB2YXIgZnVsbFBhdGggPSBkcGRGdWxsUGF0aChp" +
            "bnB1dCwgaG9zdCk7CiAgdmFyIGRhdGEgPSBhd2FpdCBkcGRTaWduZWRKc29uKGN0eCwgJ0dFVCcsIGZ1bGxQYXRoKTsKICB2YXIg" +
            "Y2FyZHMgPSBBcnJheS5pc0FycmF5KGRhdGEgJiYgZGF0YS5jYXJkcykgPyBkYXRhLmNhcmRzIDogW107CiAgdmFyIGxpc3QgPSBb" +
            "XTsKICBmb3IgKHZhciBpID0gMDsgaSA8IGNhcmRzLmxlbmd0aDsgaSsrKSB7CiAgICB2YXIgY2FyZCA9IGNhcmRzW2ldOwogICAg" +
            "aWYgKCFjYXJkKSBjb250aW51ZTsKICAgIHZhciB2aWQgPSBTdHJpbmcoY2FyZC5pZCB8fCBjYXJkLnZhcmlhbnRfaWQgfHwgJycp" +
            "LnRyaW0oKTsKICAgIHZhciBuYW1lID0gU3RyaW5nKGNhcmQudGl0bGUgfHwgY2FyZC5uYW1lIHx8ICcnKS50cmltKCk7CiAgICBp" +
            "ZiAoIXZpZCB8fCAhbmFtZSkgY29udGludWU7CiAgICB2YXIga2luZCA9IFN0cmluZyhjYXJkLmNvbnRlbnRfa2luZCB8fCAnJyk7" +
            "CiAgICBsaXN0LnB1c2goewogICAgICB2b2RfaWQ6IHZpZCwKICAgICAgdm9kX25hbWU6IG5hbWUsCiAgICAgIHZvZF9waWM6IFN0" +
            "cmluZyhjYXJkLnBvc3Rlcl91cmwgfHwgY2FyZC5wb3N0ZXIgfHwgJycpLAogICAgICB2b2RfcmVtYXJrczogU3RyaW5nKGNhcmQu" +
            "cmVtYXJrcyB8fCAnJyksCiAgICAgIHZvZF95ZWFyOiBjYXJkLnllYXIgPyBTdHJpbmcoY2FyZC55ZWFyKSA6ICcnLAogICAgICB0" +
            "eXBlX25hbWU6IERQRF9LSU5EX05BTUVTW2tpbmRdIHx8IGtpbmQsCiAgICB9KTsKICB9CiAgdmFyIHBhZ2luYXRpb24gPSAoZGF0" +
            "YSAmJiBkYXRhLnBhZ2luYXRpb24pIHx8IHt9OwogIHZhciB0b3RhbCA9IE51bWJlcihwYWdpbmF0aW9uLnRvdGFsKSB8fCAwOwog" +
            "IHZhciBsaW1pdCA9IE51bWJlcihwYWdpbmF0aW9uLmxpbWl0KSB8fCAyNDsKICB2YXIgcGFnZSA9IChjdHggJiYgY3R4LnBhZ2Up" +
            "IHx8IDE7CiAgdmFyIHBhZ2Vjb3VudCA9IHBhZ2U7CiAgaWYgKHRvdGFsID4gMCAmJiBsaW1pdCA+IDApIHBhZ2Vjb3VudCA9IE1h" +
            "dGgubWF4KHBhZ2UsIE1hdGguY2VpbCh0b3RhbCAvIGxpbWl0KSk7CiAgZWxzZSBpZiAocGFnaW5hdGlvbi5oYXNfbW9yZSkgcGFn" +
            "ZWNvdW50ID0gcGFnZSArIDE7CiAgcmV0dXJuIHsgcGFnZTogcGFnZSwgcGFnZWNvdW50OiBwYWdlY291bnQsIGxpc3Q6IGxpc3Qg" +
            "fTsKfQoKYXN5bmMgZnVuY3Rpb24gZHBkRXBpc29kZXMoY3R4LCBlbmNvZGVkSWQpIHsKICB2YXIgZXBpc29kZXMgPSBbXTsKICB2" +
            "YXIgc2VlbiA9IHt9OwogIHZhciBvZmZzZXQgPSAwOwogIHZhciBsaW1pdCA9IDQ4OwogIGZvciAodmFyIHJvdW5kID0gMDsgcm91" +
            "bmQgPCAzMDsgcm91bmQrKykgewogICAgdmFyIHBhdGggPSAnL3YxL2NhdGFsb2cvJyArIGVuY29kZWRJZCArICcvZXBpc29kZXM/" +
            "bGltaXQ9JyArIGxpbWl0ICsgJyZvZmZzZXQ9JyArIG9mZnNldCArICcmZmFsbGJhY2s9ZGVmYXVsdCc7CiAgICB2YXIgZGF0YSA9" +
            "IGF3YWl0IGRwZFNpZ25lZEpzb24oY3R4LCAnR0VUJywgcGF0aCk7CiAgICB2YXIgYmF0Y2ggPSBBcnJheS5pc0FycmF5KGRhdGEg" +
            "JiYgZGF0YS5lcGlzb2RlcykgPyBkYXRhLmVwaXNvZGVzIDogW107CiAgICBmb3IgKHZhciBpID0gMDsgaSA8IGJhdGNoLmxlbmd0" +
            "aDsgaSsrKSB7CiAgICAgIHZhciBlcCA9IGJhdGNoW2ldOwogICAgICB2YXIga2V5ID0gU3RyaW5nKChlcCAmJiAoZXAudG9rZW4g" +
            "fHwgZXAuaWQpKSB8fCAnJykudHJpbSgpOwogICAgICBpZiAoa2V5ICYmICFzZWVuW2tleV0pIHsKICAgICAgICBzZWVuW2tleV0g" +
            "PSB0cnVlOwogICAgICAgIGVwaXNvZGVzLnB1c2goZXApOwogICAgICB9CiAgICB9CiAgICB2YXIgcGFnaW5hdGlvbiA9IChkYXRh" +
            "ICYmIGRhdGEuZXBpc29kZV9wYWdpbmF0aW9uKSB8fCB7fTsKICAgIGlmICghcGFnaW5hdGlvbi5oYXNfbW9yZSB8fCAhYmF0Y2gu" +
            "bGVuZ3RoKSBicmVhazsKICAgIHZhciBuZXh0T2Zmc2V0ID0gcGFnaW5hdGlvbi5uZXh0X29mZnNldCAhPT0gdW5kZWZpbmVkICYm" +
            "IHBhZ2luYXRpb24ubmV4dF9vZmZzZXQgIT09IG51bGwKICAgICAgPyBOdW1iZXIocGFnaW5hdGlvbi5uZXh0X29mZnNldCkKICAg" +
            "ICAgOiBvZmZzZXQgKyBiYXRjaC5sZW5ndGg7CiAgICBpZiAoIU51bWJlci5pc0Zpbml0ZShuZXh0T2Zmc2V0KSB8fCBuZXh0T2Zm" +
            "c2V0IDw9IG9mZnNldCkgYnJlYWs7CiAgICBvZmZzZXQgPSBuZXh0T2Zmc2V0OwogIH0KICByZXR1cm4gZXBpc29kZXM7Cn0K",
        "changzhang":
            "Ly8gUGFuZGEgRFJQWSDljZXnq5nnpLrkvovjgILnq5nngrnot6/lvoTlkozpgInmi6nlmajlj4LogIMgaHR0cHM6Ly9naXRodWIu" +
            "Y29tL3pzYW5kaWFuNzcvdHZib3gvYmxvYi9tYXN0ZXIvanMv5Y6C6ZW/6LWE5rqQLmpzCnZhciBydWxlID0gewogIHRpdGxlOiAn" +
            "5Y6C6ZW/6LWE5rqQJywKICBob3N0OiAnaHR0cHM6Ly93d3cuNGtjei5jb20nLAogIGhlYWRlcnM6IHsKICAgICdVc2VyLUFnZW50" +
            "JzogJ01vemlsbGEvNS4wIChMaW51eDsgQW5kcm9pZCAxMCkgQXBwbGVXZWJLaXQvNTM3LjM2IChLSFRNTCwgbGlrZSBHZWNrbykg" +
            "Q2hyb21lLzEyMC4wLjAuMCBNb2JpbGUgU2FmYXJpLzUzNy4zNicsCiAgICAnQWNjZXB0LUxhbmd1YWdlJzogJ3poLUNOLHpoO3E9" +
            "MC45JywKICB9LAogIGNsYXNzX25hbWU6ICfmnIDmlrDnlLXlvbEm6LGG55OjVG9wMjUwJumrmOWIhuW9seinhibljY7or63nlLXl" +
            "vbEm5qyn576O55S15b2xJumfqeWbveeUteW9sSbml6XmnKznlLXlvbEm576O5YmnJumfqeWJpybml6Xliacm5Zu95Lqn5YmnJueV" +
            "quWJpybmtbflpJbliacm5Ymn5Zy654mIJuWFqOmDqOW9seeJhycsCiAgY2xhc3NfdXJsOiAnenVpeGluZGlhbnlpbmcmZGJ0b3Ay" +
            "NTAmZ2FvZmVueWluZ3NoaSZodWF5dWRpYW55aW5nJm91bWVpZGlhbnlpbmcmaGFuZ3VvZGlhbnlpbmcmcmliZW5kaWFueWluZyZt" +
            "ZWlqdXR0Jmhhbmp1dHYmcmlqdSZnY2omZmFuanUmaGFpd2FpanVxaXRhJmRvbmdtYW5qdWNoYW5nYmFuJm1vdmllX2J0JywKICBo" +
            "b21lVXJsOiAnL3p1aXhpbmRpYW55aW5nJywKICB1cmw6ICcvZnljbGFzcy9wYWdlL2Z5cGFnZVsvZnljbGFzc10nLAogIHNlYXJj" +
            "aFVybDogJy9uaW1hc2lsZT9xPSoqJywKICDmjqjojZA6IGN6TGlzdCwKICDkuIDnuqc6IGN6TGlzdCwKICDmkJzntKI6IGN6TGlz" +
            "dCwKCiAg5LqM57qnOiBhc3luYyBmdW5jdGlvbihpbnB1dCwgY3R4KSB7CiAgICB2YXIgaHRtbCA9IGF3YWl0IGN0eC5yZXF1ZXN0" +
            "KGlucHV0LCB7IGhlYWRlcnM6IHsgUmVmZXJlcjogY3R4Lmhvc3QgKyAnLycgfSB9KTsKICAgIHZhciBuYW1lID0gcGRmaChodG1s" +
            "LCAnLm1vdmllZHRlYWlsX3R0IGgxJiZUZXh0JykudHJpbSgpOwogICAgaWYgKCFuYW1lKSBuYW1lID0gKHBkZmgoaHRtbCwgJ3Rp" +
            "dGxlJiZUZXh0JykubWF0Y2goL+OAiihbXuOAi10rKeOAiy8pIHx8IFtdKVsxXTsKICAgIHZhciBpbmZvID0ge307CiAgICBwZGZh" +
            "KGh0bWwsICcubW92aWVkdGVhaWxfbGlzdCBsaScpLmZvckVhY2goZnVuY3Rpb24oaXRlbSkgewogICAgICB2YXIgZmllbGQgPSBw" +
            "ZGZoKGl0ZW0sICdsaSYmVGV4dCcpLnRyaW0oKS5tYXRjaCgvXihbXu+8mjpdKylb77yaOl0oW1xzXFNdKikkLyk7CiAgICAgIGlm" +
            "IChmaWVsZCkgaW5mb1tmaWVsZFsxXS50cmltKCldID0gZmllbGRbMl0ucmVwbGFjZSgvXHMrL2csICcgJykudHJpbSgpOwogICAg" +
            "fSk7CgogICAgdmFyIHNlZW4gPSBuZXcgU2V0KCksIGVwaXNvZGVzID0gW107CiAgICBwZGZhKGh0bWwsICcucGFseV9saXN0X2J0" +
            "biBhW2hyZWZdJykuZm9yRWFjaChmdW5jdGlvbihsaW5rKSB7CiAgICAgIHZhciBocmVmID0gcGRmaChsaW5rLCAnYSYmaHJlZicp" +
            "LnRyaW0oKTsKICAgICAgaWYgKCFocmVmIHx8IC9eKD86I3xqYXZhc2NyaXB0OikvaS50ZXN0KGhyZWYpKSByZXR1cm47CiAgICAg" +
            "IHZhciB1cmwgPSBjdHguYWJzb2x1dGUoaHJlZik7CiAgICAgIGlmIChzZWVuLmhhcyh1cmwpKSByZXR1cm47CiAgICAgIHNlZW4u" +
            "YWRkKHVybCk7CiAgICAgIHZhciBsYWJlbCA9IHBkZmgobGluaywgJ2EmJlRleHQnKS5yZXBsYWNlKC9bJCNdL2csICcgJykudHJp" +
            "bSgpIHx8ICfnrKwnICsgKGVwaXNvZGVzLmxlbmd0aCArIDEpICsgJ+mbhic7CiAgICAgIC8vICQg5ZCO6Z2i55u05o6l5YaZ5pKt" +
            "5pS+6aG1IFVSTO+8jOmAieS4rei/meS4gOmbhuaXtuWug+WwseaYryBsYXp5IOeahCBpbnB1dOOAggogICAgICBlcGlzb2Rlcy5w" +
            "dXNoKGxhYmVsICsgJyQnICsgdXJsKTsKICAgIH0pOwogICAgcmV0dXJuIHsKICAgICAgdm9kX2lkOiBjdHguaWQsIHZvZF9uYW1l" +
            "OiBuYW1lLCB2b2RfeWVhcjogaW5mb1sn5bm05Lu9J10sIHZvZF9hcmVhOiBpbmZvWyflnLDljLonXSwgdHlwZV9uYW1lOiBpbmZv" +
            "WyfnsbvlnosnXSwKICAgICAgdm9kX2FjdG9yOiBpbmZvWyfkuLvmvJQnXSwgdm9kX2RpcmVjdG9yOiBpbmZvWyflr7zmvJQnXSwg" +
            "dm9kX2NvbnRlbnQ6IHBkZmgoaHRtbCwgJy55cF9jb250ZXh0JiZUZXh0JykudHJpbSgpLAogICAgICB2b2RfcGljOiBjdHgucGQo" +
            "aHRtbCwgJy5keWltZyBpbWcmJmRhdGEtb3JpZ2luYWwnKSB8fCBjdHgucGQoaHRtbCwgJy5keWltZyBpbWcmJnNyYycpLAogICAg" +
            "ICB2b2RfcGxheV9mcm9tOiAn5Y6C6ZW/6LWE5rqQJywgdm9kX3BsYXlfdXJsOiBlcGlzb2Rlcy5qb2luKCcjJyksCiAgICB9Owog" +
            "IH0sCgogIGxhenk6IGFzeW5jIGZ1bmN0aW9uKGlucHV0LCBjdHgpIHsKICAgIGlmIChjek1lZGlhKGlucHV0KSkgcmV0dXJuIGN6" +
            "RGlyZWN0KGlucHV0LCBjdHguaG9zdCArICcvJyk7CiAgICB2YXIgaHRtbCA9IGF3YWl0IGN0eC5yZXF1ZXN0KGlucHV0LCB7IGhl" +
            "YWRlcnM6IHsgUmVmZXJlcjogY3R4Lmhvc3QgKyAnLycgfSB9KTsKICAgIHZhciBzcmMgPSBwZGZoKGh0bWwsICcudmlkZW9wbGF5" +
            "IGlmcmFtZSYmc3JjJykgfHwgcGRmaChodG1sLCAnaWZyYW1lLnZpZnJhbWUmJnNyYycpIHx8IHBkZmgoaHRtbCwgJ2lmcmFtZSYm" +
            "c3JjJyk7CiAgICB2YXIgcmVmZXJlciA9IGlucHV0OwogICAgaWYgKHNyYykgewogICAgICB2YXIgZnJhbWUgPSBjdHguYWJzb2x1" +
            "dGUoc3JjKTsKICAgICAgaWYgKGN6TWVkaWEoZnJhbWUpKSByZXR1cm4gY3pEaXJlY3QoZnJhbWUsIGlucHV0KTsKICAgICAgcmVm" +
            "ZXJlciA9IGpvaW5VcmwoZnJhbWUsICcvJyk7CiAgICAgIHZhciBwYXJhbSA9IGZyYW1lLm1hdGNoKC9bPyZddXJsPShbXiZdKykv" +
            "aSk7CiAgICAgIGlmIChwYXJhbSkgewogICAgICAgIHZhciB0YXJnZXQgPSBwYXJhbVsxXTsKICAgICAgICBpZiAoIWN6TWVkaWEo" +
            "dGFyZ2V0KSkgewogICAgICAgICAgdHJ5IHsgdGFyZ2V0ID0gZGVjb2RlVVJJQ29tcG9uZW50KHRhcmdldCk7IH0gY2F0Y2ggKF8p" +
            "IHsgLyog57un57ut6K+75Y+W5pKt5pS+5Zmo6aG16Z2i44CCICovIH0KICAgICAgICB9CiAgICAgICAgaWYgKGN6TWVkaWEodGFy" +
            "Z2V0KSkgcmV0dXJuIGN6RGlyZWN0KHRhcmdldCwgcmVmZXJlcik7CiAgICAgIH0KICAgICAgaHRtbCA9IGF3YWl0IGN0eC5yZXF1" +
            "ZXN0KGZyYW1lLCB7IGhlYWRlcnM6IHsgUmVmZXJlcjogaW5wdXQgfSB9KTsKICAgIH0KICAgIC8vIOermeeCueS8muaKiuaXoOWQ" +
            "jue8gOWcsOWdgOWGmeWIsCBteXN2Z++8jOWGjeWIhuWIq+e7mSBhcnQudXJsIOWSjCBhcnQudHlwZSDotYvlgLzjgIIKICAgIGh0" +
            "bWwgPSBodG1sLnJlcGxhY2UoL1xcXC8vZywgJy8nKTsKICAgIHZhciBmaWxlID0gaHRtbC5tYXRjaCgvXGIoPzpjb25zdHx2YXJ8" +
            "bGV0KVxzK215c3ZnXHMqPVxzKlsnIl0oaHR0cHM/OlwvXC9bXiciXHM8Pl0rKVsnIl0vaSk7CiAgICB2YXIga2luZCA9IGh0bWwu" +
            "bWF0Y2goL1xiYXJ0XC50eXBlXHMqPVxzKlsnIl0obXA0fGhsc3xtM3U4KVsnIl0vaSk7CiAgICBpZiAoZmlsZSAmJiBraW5kICYm" +
            "IC9cYmFydFwudXJsXHMqPVxzKm15c3ZnXGIvLnRlc3QoaHRtbCkpIHsKICAgICAgcmV0dXJuIGN6RGlyZWN0KGZpbGVbMV0sIHJl" +
            "ZmVyZXIsIGtpbmRbMV0udG9Mb3dlckNhc2UoKSA9PT0gJ21wNCcgPyAnbXA0JyA6ICdobHMnKTsKICAgIH0KICAgIHZhciBtZWRp" +
            "YSA9IGh0bWwubWF0Y2goL2h0dHBzPzpcL1wvW14iJ1xzPD4/I10rXC4oPzptM3U4fG1wNCkoPzpcP1teIidcczw+XSopPyg/PVsi" +
            "J1xzPD5dfCQpL2kpOwogICAgaWYgKG1lZGlhKSByZXR1cm4gY3pEaXJlY3QobWVkaWFbMF0sIHJlZmVyZXIpOwogICAgLy8g5YW2" +
            "5L2Z5Yqo5oCB6aG16Z2i5Lqk57uZ5pSv5oyB572R6aG16Kej5p6Q55qE5a6i5oi356uv44CCCiAgICByZXR1cm4geyBwYXJzZTog" +
            "MSwgdXJsOiBpbnB1dCwgaGVhZGVyOiB7IFJlZmVyZXI6IGN0eC5ob3N0ICsgJy8nIH0gfTsKICB9LAp9OwoKYXN5bmMgZnVuY3Rp" +
            "b24gY3pMaXN0KGlucHV0LCBjdHgpIHsKICB2YXIgaHRtbCA9IGF3YWl0IGN0eC5yZXF1ZXN0KGlucHV0LCB7IGhlYWRlcnM6IHsg" +
            "UmVmZXJlcjogY3R4Lmhvc3QgKyAnLycgfSB9KTsKICB2YXIgc2VlbiA9IG5ldyBTZXQoKSwgbGlzdCA9IFtdOwogIHBkZmEoaHRt" +
            "bCwgJ2xpJykuZm9yRWFjaChmdW5jdGlvbihjYXJkKSB7CiAgICB2YXIgcGF0aCA9IHBkZmgoY2FyZCwgJ2FbaHJlZio9Ii9tb3Zp" +
            "ZS8iXSYmaHJlZicpLm1hdGNoKC9cL21vdmllXC9cZCtcLmh0bWwvKTsKICAgIGlmICghcGF0aCB8fCBzZWVuLmhhcyhwYXRoWzBd" +
            "KSkgcmV0dXJuOwogICAgdmFyIG5hbWUgPSAocGRmaChjYXJkLCAnLmR5dGl0IGEmJlRleHQnKSB8fCBwZGZoKGNhcmQsICdpbWcm" +
            "JmFsdCcpKS50cmltKCk7CiAgICBpZiAoIW5hbWUpIHJldHVybjsKICAgIHNlZW4uYWRkKHBhdGhbMF0pOwogICAgdmFyIHBpYyA9" +
            "IHBkZmgoY2FyZCwgJ2ltZyYmZGF0YS1vcmlnaW5hbCcpIHx8IHBkZmgoY2FyZCwgJ2ltZyYmc3JjJyk7CiAgICBsaXN0LnB1c2go" +
            "eyB2b2RfaWQ6IGN0eC5ob3N0ICsgcGF0aFswXSwgdm9kX25hbWU6IG5hbWUsCiAgICAgIHZvZF9waWM6IHBpYyAmJiAhcGljLmlu" +
            "Y2x1ZGVzKCdibGFuay5naWYnKSA/IGN0eC5hYnNvbHV0ZShwaWMpIDogJycsCiAgICAgIHZvZF9yZW1hcmtzOiAocGRmaChjYXJk" +
            "LCAnLmppZGkgc3BhbiYmVGV4dCcpIHx8IHBkZmgoY2FyZCwgJy5oZGluZm8gc3BhbiYmVGV4dCcpKS50cmltKCkgfSk7CiAgfSk7" +
            "CiAgdmFyIHBhZ2Vjb3VudCA9IGN0eC5wYWdlOwogIGlmIChjdHguY2F0ZWdvcnkpIHsKICAgIGZvciAodmFyIG1hdGNoIG9mIGh0" +
            "bWwubWF0Y2hBbGwoL1wvcGFnZVwvKFxkKykvZykpIHBhZ2Vjb3VudCA9IE1hdGgubWF4KHBhZ2Vjb3VudCwgTnVtYmVyKG1hdGNo" +
            "WzFdKSk7CiAgfQogIHJldHVybiB7IHBhZ2U6IGN0eC5wYWdlLCBwYWdlY291bnQ6IHBhZ2Vjb3VudCwgbGlzdDogbGlzdCB9Owp9" +
            "CgpmdW5jdGlvbiBjek1lZGlhKHVybCkgeyByZXR1cm4gL15odHRwcz86XC9cL1tePyNcc10rXC4oPzptM3U4fG1wNCkoPzpbPyNd" +
            "fCQpL2kudGVzdCh1cmwpOyB9CgpmdW5jdGlvbiBjekRpcmVjdCh1cmwsIHJlZmVyZXIsIHR5cGUpIHsKICByZXR1cm4geyBwYXJz" +
            "ZTogMCwgdXJsOiB1cmwucmVwbGFjZSgvJig/OmFtcHwjMCozOCk7L2csICcmJyksCiAgICB0eXBlOiB0eXBlIHx8ICgvXC5tM3U4" +
            "JC9pLnRlc3QodXJsLnNwbGl0KC9bPyNdLylbMF0pID8gJ2hscycgOiAnbXA0JyksIGhlYWRlcjogeyBSZWZlcmVyOiByZWZlcmVy" +
            "IH0gfTsKfQo=",
    ]
}
