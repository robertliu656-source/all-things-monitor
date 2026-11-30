import Cocoa
import ApplicationServices
import Carbon
import CryptoKit
func attr(_ e:AXUIElement,_ k:String)->AnyObject? { var v:CFTypeRef?; AXUIElementCopyAttributeValue(e,k as CFString,&v); return v }
func children(_ e:AXUIElement)->[AXUIElement] {attr(e,kAXChildrenAttribute) as? [AXUIElement] ?? []}
func role(_ e:AXUIElement)->String {attr(e,kAXRoleAttribute) as? String ?? ""}
func texts(_ e:AXUIElement,_ d:Int=0)->[String] {if d>35{return []};if role(e)=="AXStaticText" {return [attr(e,kAXValueAttribute) as? String ?? ""]};return children(e).flatMap{ texts($0,d+1) }}
func digest(_ s:String)->String {SHA256.hash(data:Data(s.utf8)).map{String(format:"%02x",$0)}.joined()}
struct Row {let speaker:String;let text:String}
struct LatestReply { let key:String; let text:String }
func latestReply(_ rows:[Row],_ title:String)->LatestReply? {
 var user="";var latest:LatestReply?
 for row in rows {if row.speaker=="你" {user=row.text} else if row.speaker==title {latest=LatestReply(key:digest(title+"\n"+user),text:row.text)}}
 return latest
}
struct LatestTracker {
 var settleSeconds:TimeInterval=0.8;var context="";var initialized=false;var seen=Set<String>();var delivered="";var key="";var pending="";var since=Date.distantPast
 mutating func observe(_ title:String,_ reply:LatestReply,now:Date)->(String,Bool)? {
 let fingerprint=digest(reply.text)
 if !initialized || context != title {context=title;initialized=true;key=reply.key;delivered=reply.text;seen.insert(fingerprint);pending="";return nil}
 if reply.text==delivered || seen.contains(fingerprint) {return nil}
 let candidate=reply.key+fingerprint
 if pending != candidate {pending=candidate;since=now;return nil}
 guard now.timeIntervalSince(since)>=settleSeconds else{return nil}
 let same=key==reply.key && reply.text.hasPrefix(delivered)
 let delta=same ? String(reply.text.dropFirst(delivered.count)) : reply.text
 key=reply.key;delivered=reply.text;pending="";seen.insert(fingerprint)
 return (delta,!same)
 }
}
func extract(_ root:AXUIElement)->(String,[Row]) {
 var title="";var rows=[Row]()
 func walk(_ e:AXUIElement,_ d:Int){if d>35{return};let cs=children(e)
 if role(e)=="AXHeading" && title.isEmpty {title=texts(e).joined()}
 if cs.count>=2, role(e)=="AXGroup", role(cs[0])=="AXGroup", role(cs[1])=="AXGroup" {
 let hs=children(cs[0]); if hs.count==1, role(hs[0])=="AXStaticText" {
 let speaker=texts(cs[0]).joined()
 if !speaker.isEmpty && (speaker==title || speaker=="你" || speaker=="自动审核") {let body=texts(cs[1]).joined(separator:"\n");if !body.isEmpty{rows.append(Row(speaker:speaker,text:body));return}}
 }}
 for c in cs{walk(c,d+1)}
 };walk(root,0);return(title,rows)
}
final class Monitor:NSObject,NSApplicationDelegate,NSSpeechSynthesizerDelegate {
 let synth=NSSpeechSynthesizer();var item:NSStatusItem!;var menu=NSMenu();var timer:Timer?;var queue=[String]();var last="";var muted=false;var paused=false;var context="";var tracker=LatestTracker();var hotkeys=[EventHotKeyRef?]();var slashAt:TimeInterval?;var lastScan=Date.distantPast;var lastStatusWrite=Date.distantPast;var stateItem=NSMenuItem()
 let support=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/OpenClose/Grok Monitor")
 let logDir=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/OpenClose/Grok Monitor")
 func log(_ s:String){let line="\(ISO8601DateFormatter().string(from:Date())) \(s)\n";try? FileManager.default.createDirectory(at:logDir,withIntermediateDirectories:true);let p=logDir.appendingPathComponent("grok_monitor.log");if !FileManager.default.fileExists(atPath:p.path){try? Data().write(to:p)};if let h=try? FileHandle(forWritingTo:p){h.seekToEndOfFile();h.write(Data(line.utf8));try? h.close()}}
 func applicationDidFinishLaunching(_ n:Notification){
 try? FileManager.default.createDirectory(at:support,withIntermediateDirectories:true)
 let config=support.appendingPathComponent("config.txt");if !FileManager.default.fileExists(atPath:config.path){try? "voice=system\nwpm=260\nvolume=1.0\npoll_seconds=0.4\nsettle_seconds=0.8\n".write(to:config,atomically:true,encoding:.utf8)}
 var settings=[String:String]();for l in ((try? String(contentsOf:config,encoding:.utf8)) ?? "").split(separator:"\n"){let kv=l.split(separator:"=",maxSplits:1);if kv.count==2{settings[String(kv[0])]=String(kv[1])}}
 tracker.settleSeconds=max(0.3,Double(settings["settle_seconds"] ?? "0.8") ?? 0.8)
 let pollSeconds=max(0.2,Double(settings["poll_seconds"] ?? "0.4") ?? 0.4)
 let vq=(settings["voice"] ?? "system").trimmingCharacters(in:.whitespacesAndNewlines);if !vq.isEmpty && vq.lowercased() != "system"{let v=NSSpeechSynthesizer.availableVoices.first{(NSSpeechSynthesizer.attributes(forVoice:$0)[.name] as? String ?? "").localizedCaseInsensitiveContains(vq)};if let v=v{synth.setVoice(v)}};synth.rate=Float(settings["wpm"] ?? "260") ?? 260;synth.volume=Float(settings["volume"] ?? "1") ?? 1;synth.delegate=self
 item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength);item.button?.title="Grok 朗读";item.button?.setAccessibilityLabel("Grok Monitor 朗读控制")
 stateItem.title="正在连接 Grok Bot";menu.addItem(stateItem)
 for (t,a) in [("暂停／继续",#selector(pause)),("静音／取消静音",#selector(mute)),("重读上一条",#selector(replay)),("复制上一条",#selector(copyLast)),("跳过当前朗读",#selector(skip)),("打开使用说明",#selector(help)),("退出 Grok Monitor",#selector(quit))]{let m=NSMenuItem(title:t,action:a,keyEquivalent:"");m.target=self;menu.addItem(m)};item.menu=menu
 let me=Unmanaged.passUnretained(self).toOpaque();var spec=EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed));InstallEventHandler(GetApplicationEventTarget(),{_,event,ptr in var id=EventHotKeyID();GetEventParameter(event!,EventParamName(kEventParamDirectObject),EventParamType(typeEventHotKeyID),nil,MemoryLayout<EventHotKeyID>.size,nil,&id);let obj=Unmanaged<Monitor>.fromOpaque(ptr!).takeUnretainedValue();switch id.id{case 1:obj.slashPress();case 2:obj.mute();case 4:obj.copyLast();default:obj.skip()};return noErr},1,&spec,me,nil)
 for (i,key) in [(1,UInt32(kVK_ANSI_Slash)),(5,UInt32(kVK_ANSI_K))]{var ref:EventHotKeyRef?;let result=RegisterEventHotKey(key,UInt32(optionKey|cmdKey),EventHotKeyID(signature:0x47524f4b,id:UInt32(i)),GetApplicationEventTarget(),0,&ref);hotkeys.append(ref);log("hotkey \(i) result=\(result)")}
 if !AXIsProcessTrusted(){let opts=[kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary;_ = AXIsProcessTrustedWithOptions(opts)}
 timer=Timer(timeInterval:pollSeconds,repeats:true){[weak self]_ in self?.scan()};RunLoop.main.add(timer!,forMode:.common);log("started version=0.1.4");scan()
 }
 func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows flag:Bool)->Bool {
 queue.removeAll();synth.stopSpeaking();muted=false;paused=false;scan();log("reopen resumed=true");return false
 }
 func scan(){let started=Date();defer{lastScan=Date();if Date().timeIntervalSince(lastStatusWrite)>=1 {lastStatusWrite=Date();let state:[String:Any] = ["scan_ms":Int(Date().timeIntervalSince(started)*1000),"version":"0.1.4","pid":ProcessInfo.processInfo.processIdentifier,"permission":AXIsProcessTrusted(),"paused":paused,"muted":muted,"queue":queue.count,"speaking":synth.isSpeaking,"status":stateItem.title,"updatedAt":Date().timeIntervalSince1970];if let data=try? JSONSerialization.data(withJSONObject:state){try? data.write(to:support.appendingPathComponent("status.json"),options:.atomic)}}};guard AXIsProcessTrusted() else{stateItem.title="需要允许辅助功能权限";return};guard let app=NSRunningApplication.runningApplications(withBundleIdentifier:"com.anysphere.sand").first else{stateItem.title="等待打开 Grok Bot";return};let ax=AXUIElementCreateApplication(app.processIdentifier);guard let windows=attr(ax,kAXWindowsAttribute) as? [AXUIElement],let win=windows.first else{return};let (title,rows)=extract(win);guard !title.isEmpty,!rows.isEmpty else{stateItem.title="当前窗口没有可读对话";return}
 let changed=context != title
 if changed{context=title;queue.removeAll();synth.stopSpeaking()}
 stateItem.title=muted ? "已静音" : paused ? "已暂停" : "监听中：\(title)"
 guard let latest=latestReply(rows,title) else{return}
 last=latest.text
 if let (delta,isNew)=tracker.observe(title,latest,now:Date()), !muted, !delta.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty {
 if isNew {queue.removeAll();synth.stopSpeaking()}
 queue.append(delta);log("queued_latest id=\(digest(latest.text).prefix(16)) chars=\(delta.count) new=\(isNew)");DispatchQueue.main.async{self.playNext()}
 }
 }

 func playNext(){if muted || paused || synth.isSpeaking || queue.isEmpty{return};let t=queue.removeFirst();let ok=synth.startSpeaking(t);log("speech_start accepted=\(ok) chars=\(t.count)")}
 func speechSynthesizer(_ sender:NSSpeechSynthesizer,didFinishSpeaking finishedSpeaking:Bool){log("speech_finish complete=\(finishedSpeaking)");DispatchQueue.main.async{self.playNext()}}
 func slashPress(){let now=ProcessInfo.processInfo.systemUptime;if let previous=slashAt,now-previous<=0.45{slashAt=nil;replay();log("double_slash replay=true")}else{slashAt=now;pause()}}
 @objc func pause(){paused.toggle();if paused{synth.pauseSpeaking(at:.immediateBoundary)}else{synth.continueSpeaking();playNext()};log("paused=\(paused)")}
 @objc func mute(){muted.toggle();if muted{queue.removeAll();synth.stopSpeaking()};log("muted=\(muted)")}
 @objc func replay(){if Date().timeIntervalSince(lastScan)>1{scan()};if !last.isEmpty{muted=false;paused=false;queue.removeAll();synth.stopSpeaking();queue.append(last);DispatchQueue.main.async{self.playNext()}}}
 @objc func copyLast(){NSPasteboard.general.clearContents();NSPasteboard.general.setString(last,forType:.string)}
 @objc func skip(){synth.stopSpeaking();DispatchQueue.main.async{self.playNext()}}
 @objc func help(){NSWorkspace.shared.open(Bundle.main.resourceURL!.appendingPathComponent("使用说明.txt"))}
 @objc func quit(){synth.stopSpeaking();NSApp.terminate(nil)}
}
let app=NSApplication.shared;app.setActivationPolicy(.accessory);let delegate=Monitor();app.delegate=delegate;app.run()
