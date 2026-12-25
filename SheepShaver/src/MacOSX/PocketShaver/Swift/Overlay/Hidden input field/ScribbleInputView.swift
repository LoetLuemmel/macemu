//
//  ScribbleInputView.swift
//  PocketShaver
//
//  A writing strip for Apple Pencil handwriting. iPadOS Scribble turns what is written on it
//  into text, and the text reaches the guest as key presses through the same path as the soft
//  keyboard (HiddenInputFieldDelegate). So a field in any Mac application -- an IP address in a
//  control panel, a name in a dialog -- can be filled in with the Pencil.
//
//  Scribble only works when writing ON an editable text field. The soft keyboard's field is
//  hidden and has no size, so it can never receive handwriting; this strip is a visible field
//  that shows no keyboard of its own.
//

import UIKit

/// The editable field Scribble writes into. It never shows a keyboard: an empty input view
/// replaces it, so tapping the strip with a finger does not cover the screen.
final class ScribbleTextField: UITextField {
	override init(frame: CGRect) {
		super.init(frame: frame)
		translatesAutoresizingMaskIntoConstraints = false
		autocapitalizationType = .none
		autocorrectionType = .no
		spellCheckingType = .no
		smartDashesType = .no
		smartQuotesType = .no
		smartInsertDeleteType = .no
		// The field keeps the last words sent (see ScribbleFieldDelegate). At 1 pt they take no room,
		// so a pen stroke never lands on them: Scribble then appends and sets the spaces itself,
		// where at full size it read new words as corrections of the invisible old ones.
		font = .systemFont(ofSize: 1)
		if #available(iOS 17.0, *) {
			inlinePredictionType = .no
		}
		// No word suggestions and no shortcut bar while writing.
		inputAssistantItem.leadingBarButtonGroups = []
		inputAssistantItem.trailingBarButtonGroups = []
		text = "  " // As HiddenInputField: something to delete, so a scratch-out sends a backspace.
		textColor = .clear
		tintColor = .clear
		inputView = UIView(frame: .zero)
		inputAccessoryView = nil
	}

	required init?(coder: NSCoder) { fatalError() }

	// What is typed goes to the guest and the text here is reset behind UIKit's back, so there is
	// nothing to undo. iPadOS still offered it: a three-finger swipe replayed a typing step against
	// text that was no longer there, and the exception (out of range) ended the app.
	override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
	override var undoManager: UndoManager? { nil }
}

// SCRIBBLE-PURE-BEGIN (Foundation only: replayed on a Mac by scribble-tests/run.sh)
/// Scribble treats every "." as the end of a sentence and puts a space after it: "192.168.1.10"
/// arrives as "192. 168. 3. 101", in pieces -- the space may end one piece ("192. "), start the
/// next (" 168.") or come alone (" "). So a space after a digit followed by "." or ":" is held
/// back until the next character arrives: a digit drops it, anything else lets it through.
/// Prose keeps its spaces ("Hello. World", "Page 3. Next").
struct ScribbleSpacingFilter {
	private var tail: [Character] = []   // the last two characters sent
	private var pendingSpace = false
	private var pendingAfterNumberDot = false

	/// -> what to send, or nil when the input must be swallowed whole (a backspace that only
	/// removes a space that was never sent).
	mutating func filter(_ input: String) -> String? {
		if input.isEmpty {   // a backspace
			if pendingSpace {
				pendingSpace = false
				return nil
			}
			tail = []        // the context is no longer known
			return ""
		}
		var out = ""
		for char in input {
			if pendingSpace {
				pendingSpace = false
				// Scribble spaces its pieces: none after "192." before a digit, none around "@".
				let drop = char == "@" || (pendingAfterNumberDot && char.isNumber)
				if !drop {
					out.append(" ")
					remember(" ")
				}
			}
			if char == " " {
				if tail.last == "@" { continue }
				// Every space waits for the next character, which decides whether it is sent.
				pendingAfterNumberDot = tail.count == 2 && (tail[1] == "." || tail[1] == ":") && tail[0].isNumber
				pendingSpace = true
				continue
			}
			out.append(char)
			remember(char)
		}
		return out
	}

	private mutating func remember(_ char: Character) {
		tail.append(char)
		if tail.count > 2 { tail.removeFirst() }
	}
}

/// The soft keyboard's delegate, with the spacing filter in front of it.
/// The field mirrors what went to the Mac (its last words), because Scribble decides spacing,
/// joining and corrections from the text around the pen: an empty field made every word look like
/// the first, a stale full-size one made new words look like corrections of the invisible old ones.
/// Each change Scribble asks for ("replace this range with that") becomes keys for the Mac, whose
/// caret sits at the end: backspaces back to where the change starts, then the change and what
/// followed it, typed again.
struct ScribbleEditor {
	private(set) var text = "  "    // as HiddenInputField: something left for a scratch-out to delete
	private var spacing = ScribbleSpacingFilter()

	/// After return or tab the text goes on in another line or field: Scribble starts afresh.
	mutating func reset() {
		spacing = ScribbleSpacingFilter()
		text = "  "
	}

	/// The strip's ⌫ button: one character less, here as on the Mac -- otherwise Scribble still
	/// sees the deleted word and spaces the next one after it (logged: "tolle  Sache!").
	mutating func backspace() -> String {
		let length = (text as NSString).length
		return change(NSRange(location: max(length - 1, 0), length: length > 0 ? 1 : 0), to: "")
	}

	/// -> the keys to send, "\u{8}" for a backspace.
	mutating func change(_ range: NSRange, to string: String) -> String {
		let current = text as NSString
		let location = min(range.location, current.length)
		let length = min(range.length, current.length - location)
		let tail = current.substring(from: location + length)
		var keys = ""
		for _ in 0..<(current.length - location) {
			if spacing.filter("") != nil {   // nil: the space removed was never sent
				keys += "\u{8}"
			}
		}
		let typed = string + tail
		if !typed.isEmpty {                  // the filter reads "" as one more backspace
			keys += spacing.filter(typed) ?? ""
		}
		var mirror = current.replacingCharacters(in: NSRange(location: location, length: length), with: string)
		if mirror.count > 60 {
			mirror = String(mirror.suffix(30))   // some context, not the whole letter
		}
		if !mirror.hasPrefix("  ") {
			mirror = "  " + mirror
		}
		text = mirror
		return keys
	}
}
/// The change from `old` to `new` as one replacement: the range of `old` that differs (after the
/// common beginning and end) and what stands there in `new`. Scribble inserts some words without
/// asking the delegate (logged 2026-12-18: "wir" appeared in the field unannounced), so the strip
/// works from what the field actually holds, not from what it was told.
func scribbleDiff(_ old: String, _ new: String) -> (range: NSRange, replacement: String)? {
	let a = Array(old.utf16), b = Array(new.utf16)
	if a == b { return nil }
	var prefix = 0
	while prefix < a.count, prefix < b.count, a[prefix] == b[prefix] { prefix += 1 }
	var suffix = 0
	while suffix < a.count - prefix, suffix < b.count - prefix,
		  a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
	let inserted = (new as NSString).substring(with: NSRange(location: prefix, length: b.count - prefix - suffix))
	return (NSRange(location: prefix, length: a.count - prefix - suffix), inserted)
}
// SCRIBBLE-PURE-END

final class ScribbleFieldDelegate: HiddenInputFieldDelegate {
	private var editor = ScribbleEditor()

	/// Each piece as Scribble delivered it, before the filter -- shown in the strip.
	var didReceive: ((String) -> Void)?

	func backspace(in textField: UITextField) {
		let keys = editor.backspace()
		if !keys.isEmpty {
			handleInput(keys, from: textField)
		}
		textField.text = editor.text
	}

	func resetContext(of textField: UITextField) {
		editor.reset()
		textField.text = editor.text
	}

	override func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange, replacementString string: String) -> Bool {
		return true   // applied by UIKit; textChanged sends what really changed
	}

	/// Every change of the field, announced or not: what differs from the mirror goes to the Mac.
	@objc func textChanged(_ textField: UITextField) {
		let now = textField.text ?? ""
		guard let (range, replacement) = scribbleDiff(editor.text, now) else { return }
		didReceive?(replacement)
		let keys = editor.change(range, to: replacement)
		if !keys.isEmpty {
			handleInput(keys, from: textField)
		}
		if textField.text != editor.text {
			textField.text = editor.text
		}
	}
}

final class ScribbleInputView: UIView {
	/// Called with every key the strip produces, in order.
	var didInputSDLKey: ((HiddenInputFieldOutput) -> Void)? {
		didSet { fieldDelegate.didInputSDLKey = didInputSDLKey }
	}
	/// Back to the soft keyboard.
	var didTapKeyboardButton: (() -> Void)?
	/// Close the strip.
	var didTapCloseButton: (() -> Void)?

	private let fieldDelegate = ScribbleFieldDelegate()

	private lazy var textField: ScribbleTextField = {
		let field = ScribbleTextField(frame: .zero)
		field.delegate = fieldDelegate
		field.addTarget(fieldDelegate, action: #selector(ScribbleFieldDelegate.textChanged(_:)), for: .editingChanged)
		fieldDelegate.didReceive = { [weak self] piece in
			// What Scribble recognised, spaces made visible: "192.·" shows where a space came from.
			let shown = piece.isEmpty ? "⌫" : piece.replacingOccurrences(of: " ", with: "·")
			self?.hintLabel.text = "„" + shown + "“"
		}
		fieldDelegate.didSendKeys = { [weak self] keyboard, count, unmapped in
			guard let self, let shown = self.hintLabel.text else { return }
			let missing = unmapped.isEmpty ? "" : " ✗" + unmapped.joined()
			self.hintLabel.text = shown + "  → \(count) \(keyboard?.rawValue ?? "?")" + missing
		}
		return field
	}()

	private lazy var hintLabel: UILabel = {
		let label = UILabel.withoutConstraints()
		label.text = "Write here with Apple Pencil"
		label.textColor = UIColor.white.withAlphaComponent(0.45)
		label.font = .systemFont(ofSize: 22, weight: .medium)
		label.textAlignment = .center
		label.isUserInteractionEnabled = false
		return label
	}()

	private lazy var buttonStack: UIStackView = {
		let stack = UIStackView.withoutConstraints()
		stack.axis = .horizontal
		stack.spacing = 8
		stack.distribution = .fillEqually
		return stack
	}()

	init() {
		super.init(frame: .zero)
		translatesAutoresizingMaskIntoConstraints = false
		backgroundColor = UIColor.black.withAlphaComponent(0.55)
		layer.cornerRadius = 14
		layer.borderWidth = 1
		layer.borderColor = UIColor.white.withAlphaComponent(0.3).cgColor

		addSubview(hintLabel)
		addSubview(textField)
		addSubview(buttonStack)

		buttonStack.addArrangedSubview(makeButton(symbol: "delete.left", action: #selector(backspacePushed)))
		buttonStack.addArrangedSubview(makeButton(symbol: "arrow.right.to.line", action: #selector(tabPushed)))
		buttonStack.addArrangedSubview(makeButton(symbol: "return", action: #selector(returnPushed)))
		buttonStack.addArrangedSubview(makeButton(symbol: "keyboard", action: #selector(keyboardPushed)))
		buttonStack.addArrangedSubview(makeButton(symbol: "xmark", action: #selector(closePushed)))

		NSLayoutConstraint.activate([
			textField.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
			textField.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
			textField.topAnchor.constraint(equalTo: topAnchor, constant: 8),
			textField.heightAnchor.constraint(equalToConstant: 110),

			hintLabel.centerXAnchor.constraint(equalTo: textField.centerXAnchor),
			hintLabel.centerYAnchor.constraint(equalTo: textField.centerYAnchor),

			buttonStack.topAnchor.constraint(equalTo: textField.bottomAnchor, constant: 6),
			buttonStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
			buttonStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
			buttonStack.heightAnchor.constraint(equalToConstant: 40),
			buttonStack.widthAnchor.constraint(equalToConstant: 5 * 52 + 4 * 8),
		])
	}

	required init?(coder: NSCoder) { fatalError() }

	// A touch on the strip's own background (between the buttons, beside the field) must end
	// here. Passed on up the responder chain it reaches the emulator's view and becomes a mouse
	// click in the guest -- which brought the Finder to the front in the middle of a word.
	override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {}
	override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {}
	override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {}
	override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {}

	/// Take the focus, so the next stroke is handwriting at once.
	func activate() {
		_ = textField.becomeFirstResponder()
	}

	func deactivate() {
		_ = textField.resignFirstResponder()
	}

	private func makeButton(symbol: String, action: Selector) -> UIButton {
		var configuration = UIButton.Configuration.filled()
		configuration.baseForegroundColor = .white
		configuration.baseBackgroundColor = .gray
		configuration.image = UIImage(systemName: symbol)
		configuration.background.cornerRadius = 8
		let button = UIButton(configuration: configuration)
		button.translatesAutoresizingMaskIntoConstraints = false
		button.addTarget(self, action: action, for: .touchUpInside)
		return button
	}

	private func send(_ key: SDLKey) {
		didInputSDLKey?(.init(key: key, withShift: false, keyboard: nil))
	}

	@objc private func backspacePushed() { fieldDelegate.backspace(in: textField) }
	@objc private func tabPushed() {
		send(.tab)
		fieldDelegate.resetContext(of: textField)
	}
	@objc private func returnPushed() {
		send(.enter)
		fieldDelegate.resetContext(of: textField)
	}
	@objc private func keyboardPushed() { didTapKeyboardButton?() }
	@objc private func closePushed() { didTapCloseButton?() }
}
