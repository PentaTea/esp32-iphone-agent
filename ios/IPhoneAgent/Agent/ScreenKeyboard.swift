import Foundation

/// The letter keys of the on-screen keyboard, found among a screen's elements, so the fast loop types the way a
/// person does: by tapping them. Why not the board's keyboard: with Sogou in front (Duo, 2026-12-14) the board's
/// keys went into a pinyin composition that showed no candidates, and switching to the system pinyin keyboard
/// (ctrl+space) landed on English; a click on Sogou's own keys works like a finger, on any keyboard.
///
/// Vision reads a letter on only some keys (14 of 26 on a Sogou screen of that run), and the detector misses some keys
/// (K and L of its English keyboard), so the rest are placed from the letters read: the keys of a row stand at one
/// pitch, and a stretch of keys with no wide gap holds that row's letters in order. A split keyboard (Sogou on the
/// Duo's wide screen: QWERT and YUIOP, G and V on both halves) is two stretches of each row, each placed by the
/// letters read on it. On the 23 screens of that run it placed all 26 letters on each of the 8 with a keyboard
/// standing still, and nothing on the screens without one.
enum ScreenKeyboard {
    static let rows = ["qwertyuiop", "asdfghjkl", "zxcvbnm"]

    /// Each letter's key: its center in the screenshot's pixels. Empty when no letter keyboard is on screen.
    /// `elements`: ScreenElements.read of a `width` x `height` screenshot.
    static func keys(_ elements: [ScreenElement], width: Double, height: Double) -> [Character: CGPoint] {
        // keys that read as one letter, in the lower part of the screen, with their row and place in it
        var read: [(row: Int, index: Int, e: ScreenElement)] = []
        for e in elements where e.center.y > 0.4 * height {
            let t = e.text.trimmingCharacters(in: .whitespaces).lowercased()
            guard t.count == 1, let c = t.first, let row = rows.firstIndex(where: { $0.contains(c) }),
                  let i = rows[row].firstIndex(of: c) else { continue }
            read.append((row, rows[row].distance(from: rows[row].startIndex, to: i), e))
        }
        guard Set(read.map(\.row)).count >= 2 else { return [:] }  // a lone letter elsewhere is no keyboard
        let keyWidth = median(read.map { Double($0.e.box.width) }), keyHeight = median(read.map { Double($0.e.box.height) })
        // each row's keys: about one key tall, at the height of the letters read on it, no wider than a letter key
        // (shift, delete and the space bar are wider); and its letters read without a key box around them
        var stretches: [(row: Int, y: Double, keys: [ScreenElement])] = []
        for row in rows.indices {
            let ys = read.filter { $0.row == row }.map { Double($0.e.center.y) }
            guard !ys.isEmpty else { continue }
            let y = median(ys)
            let marked = Set(read.filter { $0.row == row }.map(\.e.id))
            let keys = elements.filter {
                abs(Double($0.center.y) - y) < 0.5 * keyHeight && (marked.contains($0.id) || Double($0.box.height) > 0.6 * keyHeight
                    && Double($0.box.height) < 1.5 * keyHeight && Double($0.box.width) > 0.6 * keyWidth
                    && Double($0.box.width) < 1.25 * keyWidth)
            }.sorted { $0.center.x < $1.center.x }
            // a gap wider than ~1.8 keys starts another stretch (one key the detector missed leaves ~1.3)
            var stretch: [ScreenElement] = []
            for k in keys {
                if let last = stretch.last, Double(k.box.minX - last.box.maxX) > 1.8 * keyWidth {
                    stretches.append((row, y, stretch))
                    stretch = []
                }
                stretch.append(k)
            }
            if !stretch.isEmpty { stretches.append((row, y, stretch)) }
        }
        // the pitch: the usual distance between neighbours in a stretch, over the whole keyboard
        let steps = stretches.flatMap { s in zip(s.keys, s.keys.dropFirst()).map { Double($1.center.x - $0.center.x) } }
        let pitch = steps.isEmpty ? 1.15 * keyWidth : median(steps)
        // the keyboard's sides: a stretch may hold keys the detector missed out to them, never into a split's gap
        let side = (stretches.map { Double($0.keys[0].box.minX) }.min() ?? 0,
                    stretches.map { Double($0.keys[$0.keys.count - 1].box.maxX) }.max() ?? width)
        var found: [Character: CGPoint] = [:]
        for (n, s) in stretches.enumerated() {
            let letters = Array(rows[s.row])
            let ids = Set(s.keys.map(\.id))
            let marks = read.filter { $0.row == s.row && ids.contains($0.e.id) }
            guard !marks.isEmpty else { continue }  // no letter read on it: which letters it holds is unknown
            // where index 0 would stand: the letters read agree on it (the median leaves one misread out)
            let origin = median(marks.map { Double($0.e.center.x) - pitch * Double($0.index) })
            let first = n == 0 || stretches[n - 1].row != s.row, last = n == stretches.count - 1 || stretches[n + 1].row != s.row
            let left = first ? side.0 : Double(s.keys[0].box.minX)
            let right = last ? side.1 : Double(s.keys[s.keys.count - 1].box.maxX)
            for (i, letter) in letters.enumerated() where found[letter] == nil {
                let x = origin + pitch * Double(i)
                guard x > left, x < right else { continue }  // not on this stretch
                // the key's own box when the detector found it, else where it must stand
                if let k = s.keys.first(where: { abs(Double($0.center.x) - x) < 0.35 * pitch }) {
                    found[letter] = k.center
                } else {
                    found[letter] = CGPoint(x: x, y: s.y)
                }
            }
        }
        return found
    }

    /// What tapping keys can type of `text`: its letters, lowercased (Chinese as pinyin, Pointer.typeable), and what
    /// it leaves out (spaces, digits, punctuation: other keys, which the model taps itself). The pinyin keyboard's
    /// syllable mark (xi'an) is dropped: the candidates of xian hold 西安 too.
    static func letters(_ text: String) -> (letters: String, left: String) {
        var letters = "", left = ""
        for c in Pointer.typeable(text) where c != "'" {
            if c.isASCII, c.isLetter { letters.append(Character(c.lowercased())) } else { left.append(c) }
        }
        return (letters, left)
    }

    private static func median(_ v: [Double]) -> Double {
        let s = v.sorted()
        return s.count % 2 == 1 ? s[s.count / 2] : (s[s.count / 2 - 1] + s[s.count / 2]) / 2
    }
}
