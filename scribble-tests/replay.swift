// Replays Scribble's edit requests ("replace range R with S", as logged by PSScribble) against
// ScribbleEditor and a simulated Mac text (backspace deletes the last character, anything else
// is appended). Run: scribble-tests/run.sh

struct Session {
	var editor = ScribbleEditor()
	var mac = ""
	var steps: [String] = []

	/// Like the strip: the field changes (here: as Scribble asked), then the difference to the
	/// mirror is what counts -- so an unannounced insertion is covered by the same path.
	mutating func apply(_ range: NSRange, _ string: String) {
		let field = (editor.text as NSString).replacingCharacters(in: range, with: string)
		guard let (r, s) = scribbleDiff(editor.text, field) else { return }
		let keys = editor.change(r, to: s)
		for k in keys {
			if k == "\u{8}" { if !mac.isEmpty { mac.removeLast() } } else { mac.append(k) }
		}
		steps.append("\(NSStringFromRange(range)) \(string.debugDescription) -> mac \(mac.debugDescription)")
	}
	var length: Int { (editor.text as NSString).length }
	mutating func append(_ s: String) { apply(NSRange(location: length, length: 0), s) }
	mutating func replaceLast(_ n: Int, with s: String) { apply(NSRange(location: length - n, length: n), s) }
	mutating func deleteLast(_ n: Int) { replaceLast(n, with: "") }
	mutating func insert(at offsetInWords: Int, _ s: String) { apply(NSRange(location: 2 + offsetInWords, length: 0), s) }
	mutating func replace(at offsetInWords: Int, length: Int, with s: String) {
		apply(NSRange(location: 2 + offsetInWords, length: length), s)
	}
	mutating func backspaceButton() {
		for k in editor.backspace() { if k == "\u{8}" { if !mac.isEmpty { mac.removeLast() } } else { mac.append(k) } }
		steps.append("⌫ -> mac \(mac.debugDescription)")
	}
	mutating func newLine() { editor.reset(); mac.append("\n") }   // the strip's return button
}

var failures = 0, count = 0
func check(_ name: String, _ want: String, _ build: (inout Session) -> Void) {
	var s = Session()
	build(&s)
	count += 1
	if s.mac != want {
		failures += 1
		print("FAIL \(name): got \(s.mac.debugDescription), want \(want.debugDescription)")
		s.steps.forEach { print("     \($0)") }
	}
}

check("words, space sent alone", "Hallo Claude, ich schreibe") {
	for w in ["Hallo", " ", "Claude,", " ", "ich", " ", "schreibe"] { $0.append(w) }
}
check("words, space in front", "Hallo Claude, ich") {
	for w in ["Hallo", " Claude,", " ich"] { $0.append(w) }
}
check("correction of the last word", "Jetzt") { $0.append("Jetz"); $0.replaceLast(4, with: "Jetzt") }
check("scratch-out of the last word", "eins drei") {
	for w in ["eins", " ", "zwei"] { $0.append(w) }
	$0.deleteLast(4); $0.append("drei")
}
check("scratch-out takes the space too", "eins drei") {
	for w in ["eins", " ", "zwei"] { $0.append(w) }
	$0.deleteLast(5); $0.append(" drei")
}
check("an unsent space withdrawn", "einszwei") { $0.append("eins"); $0.append(" "); $0.deleteLast(1); $0.append("zwei") }
check("space inserted inside a word (logged 17:31:08)", "Hallo Cl aude,") {
	$0.append("Hallo"); $0.append(" Claude,"); $0.insert(at: 8, " ")
}
check("word replaced inside the text (logged 17:31:10)", "Hi Claude, wie") {
	for w in ["Hallo", " Claude,", " wie"] { $0.append(w) }
	$0.replace(at: 0, length: 5, with: "Hi")
}
check("IP address", "192.168.1.10") { for w in ["192.", " 168.", " 1.", " 10"] { $0.append(w) } }
check("IP address, spaces alone", "192.168.1.10") {
	for w in ["192.", " ", "168.", " ", "1.", " ", "10"] { $0.append(w) }
}
check("mail address (logged 16:41)", "user@example.com (Test)") {
	for w in ["user", " ", "@", " ", "example.com", " ", "(Test)"] { $0.append(w) }
}
check("a word Scribble inserts without asking (logged 18:15:00)", "letzt wir Dir") {
	$0.append("letzt"); $0.append(" "); $0.append("wir"); $0.append(" "); $0.append("Dir")
}
check("diff: a repeated letter", "Hallo Hallo") { $0.append("Hallo"); $0.append(" Hallo") }
check("the ⌫ button keeps Scribble in step (logged 18:21:53)", "eine tolle Sache!") {
	for w in ["eine", " tolle", " Sade"] { $0.append(w) }
	for _ in 0..<4 { $0.backspaceButton() }
	$0.append("Sache!")   // Scribble sees "tolle " and adds no space of its own
}
check("⌫ on an empty field still deletes on the Mac", "Hall") {
	$0.append("Hallo"); $0.newLine(); $0.backspaceButton(); $0.backspaceButton()
}
check("date keeps its space", "am 12. Mai") { for w in ["am", " 12.", " Mai"] { $0.append(w) } }
check("umlauts", "Müller & Söhne") { for w in ["Müller", " &", " Söhne"] { $0.append(w) } }
check("return starts afresh", "Hallo Claude,\nich schreibe") {
	$0.append("Hallo"); $0.append(" Claude,"); $0.newLine(); $0.append("ich"); $0.append(" schreibe")
}
check("long text is trimmed and still corrected", (1...40).map { "wort\($0)" }.joined(separator: " ") + " Ende") {
	for i in 1...40 { $0.append(i == 1 ? "wort1" : " wort\(i)") }
	$0.append(" End"); $0.replaceLast(3, with: "Ende")
}
check("scratch-out with nothing in the field deletes on the Mac", "Hallo Clau") {
	$0.append("Hallo"); $0.append(" Claude"); $0.newLine(); $0.deleteLast(2); $0.deleteLast(1)
}

// Invariant on a random walk: whatever Scribble asks for, the Mac shows the field's text
// (less the 2-space pad) as long as no special spacing rule applies.
var rng = SystemRandomNumberGenerator()
let words = ["eins", "zwei", "drei", "vier", "fünf"]
for round in 0..<300 {
	var s = Session()
	for _ in 0..<12 {
		let len = s.length
		switch Int.random(in: 0..<5, using: &rng) {
		case 0, 1: s.append((len > 2 ? " " : "") + words.randomElement()!)
		case 2 where len > 3:
			let at = Int.random(in: 2..<len, using: &rng)
			s.apply(NSRange(location: at, length: Int.random(in: 0...(len - at), using: &rng)), words.randomElement()!)
		case 3 where len > 3: s.deleteLast(Int.random(in: 1...min(5, len - 2), using: &rng))
		default: s.append(" ")
		}
	}
	let field = String(s.editor.text.dropFirst(2))
	let shown = field.hasSuffix(" ") ? String(field.dropLast()) : field   // a trailing space waits for the next character
	count += 1
	if s.mac != shown && s.mac != field {
		failures += 1
		print("FAIL random walk \(round): mac \(s.mac.debugDescription) field \(field.debugDescription)")
		s.steps.forEach { print("     \($0)") }
		break
	}
}
print(failures == 0 ? "all \(count) checks passed" : "\(failures) of \(count) checks failed")
exit(failures == 0 ? 0 : 1)
