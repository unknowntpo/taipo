import sys
p=sys.argv[1]+'/pkg/Sources/QParent/main.swift'; s=open(p).read()
a='''        var chars = 0; var ms: [Double] = []; var clr: [Double] = []
        for c in cs {
            let o = h.transcribe(c); chars += ((o["text"] as? String) ?? "").count; ms.append(o["ms"] as! Double)'''
b='''        var chars = 0; var ms: [Double] = []; var clr: [Double] = []
        var parts: [String] = []
        defer {
            if let tp = env["QP_TEXT_OUT"] {  // memory-study: group text for scoring (scratchpad only)
                let line: [String: Any] = ["g": gi + 1, "parts": parts]
                if !FileManager.default.fileExists(atPath: tp) { FileManager.default.createFile(atPath: tp, contents: nil) }
                if let fh = FileHandle(forWritingAtPath: tp) { fh.seekToEndOfFile(); fh.write(try! JSONSerialization.data(withJSONObject: line)); fh.write(Data("\\n".utf8)); try? fh.close() }
            }
        }
        for c in cs {
            let o = h.transcribe(c); chars += ((o["text"] as? String) ?? "").count; ms.append(o["ms"] as! Double)
            parts.append((o["text"] as? String) ?? "")'''
assert s.count(a)==1; s=s.replace(a,b); open(p,'w').write(s)
