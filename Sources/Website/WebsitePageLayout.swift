import Foundation

/// How a page is laid out, measured on the same drawing as its pictures: in points, from the top left corner
/// of the page. `layout` of `page.json`.
struct WebsitePageLayout: Codable, Equatable {
    struct Box: Codable, Equatable { var x: Double; var y: Double; var width: Double; var height: Double }

    struct Block: Codable, Equatable {
        /// Position in `blocks`.
        var block: Int
        var box: Box
        var isVisible: Bool
    }

    /// Elements of one kind side by side: articles, products, cards.
    struct List: Codable, Equatable {
        var selector: String
        var item: String
        var items: Int
        /// In the first row, as drawn.
        var columns: Int
        /// Its elements lead to what the page lists (`items` of `page.json`).
        var isCollection: Bool
        var box: Box
        var itemWidth: Double
        /// Between two columns; nil with one.
        var gap: Double?
        /// The block it is in.
        var block: Int?
    }

    struct Header: Codable, Equatable {
        var box: Box
        /// CSS `position`.
        var position: String
        /// Nil when it is neither: half transparent, for instance.
        var isTransparent: Bool?
    }

    struct Font: Codable, Equatable {
        /// `loaded`: from a file of the site. `onThisMac`: a font of this Mac. `missing`: written with another one.
        enum State: String, Codable { case loaded, onThisMac = "on-this-mac", missing }
        var family: String
        var weights: [String]
        var state: State
    }

    struct Screen: Codable, Equatable {
        var width: Int
        /// Of the whole page, also where the picture is cut.
        var height: Int
        /// From the left edge of the leftmost block of the content to the right edge of the rightmost one. Blocks as
        /// wide as the page do not count, unless the others are only small things.
        var content: Span?
        var header: Header?
        var blocks: [Block] = []
        var lists: [List] = []
        /// The first font asked for by each text that is seen.
        var fonts: [Font] = []
    }
    struct Span: Codable, Equatable { var x: Double; var width: Double }

    var desktop: Screen?
    var mobile: Screen?

    subscript(_ screen: WebsiteScreen) -> Screen? {
        get { screen == .desktop ? desktop : mobile }
        set { if screen == .desktop { desktop = newValue } else { mobile = newValue } }
    }

    var fonts: [Font] { (desktop?.fonts ?? []) + (mobile?.fonts ?? []) }

    static func content(_ blocks: [Block], of page: [WebsiteBlock], width: Double) -> Span? {
        let boxes = blocks.filter { entry in
            let isContent = page.indices.contains(entry.block) && [nil, .content].contains(page[entry.block].region)
            // A slide waiting outside the window is not a column.
            return isContent && entry.isVisible && entry.box.width > 0 && entry.box.x > -1 && entry.box.x + entry.box.width < width + 1
        }.map(\.box)
        func span(_ boxes: [Box]) -> Span? {
            guard let left = boxes.map(\.x).min(), let right = boxes.map({ $0.x + $0.width }).max() else { return nil }
            return .init(x: left, width: right - left)
        }
        // On a telephone the text is as wide as the page, and an icon is not a column.
        if let columns = span(boxes.filter { $0.width < width * 0.98 }), columns.width >= min(width / 2, 320) { return columns }
        return span(boxes)
    }

    /// What was seen corrects what the names said: a class may hide only on one screen, or not at all.
    func correct(_ blocks: inout [WebsiteBlock]) {
        var seen: Set<Int> = [], drawn: Set<Int> = []
        for entry in (desktop?.blocks ?? []) + (mobile?.blocks ?? []) {
            drawn.insert(entry.block)
            if entry.isVisible { seen.insert(entry.block) }
        }
        for index in drawn where blocks.indices.contains(index) {
            if seen.contains(index) { (blocks[index].isHidden, blocks[index].hiddenBy) = (false, nil) }
            else if blocks[index].isHidden != true { (blocks[index].isHidden, blocks[index].hiddenBy) = (true, WebsiteBlock.notDrawn) }
        }
    }
}

/// What to measure on a page while it is open for its pictures.
struct WebsiteProbe {
    /// For each block, the mark of its element in the copy (`WebsitePageRewriter.mark`).
    var nodes: [Int?] = []
    /// Addresses the page lists, and what its own links start from.
    var items: [String] = []
    var base = ""

    /// Runs in a world of its own, on the page as it is after its scripts. Answers in JSON.
    static let layout = #"""
    const round = v => Math.round(v * 10) / 10, rect = e => e.getBoundingClientRect();
    const box = e => { const r = rect(e); return { x: round(r.left + scrollX), y: round(r.top + scrollY), width: round(r.width), height: round(r.height) } };
    const hasSize = e => { const r = rect(e); return r.width > 0 && r.height > 0 };
    const isSeen = e => getComputedStyle(e).visibility === 'visible' && hasSize(e);
    const marked = new Map(Array.from(document.querySelectorAll(`[${mark}]`), e => [Number(e.getAttribute(mark)), e]));
    const blocks = [], indexOf = new Map();
    nodes.forEach((node, block) => {
        const e = node === null ? null : marked.get(node);
        if (!e) return;
        indexOf.set(e, block);
        // A box around floating elements has no height of its own.
        blocks.push({ block, box: box(e), isVisible: isSeen(e) || (!hasSize(e) && Array.from(e.querySelectorAll('*')).some(isSeen)) });
    });
    const blockOf = e => { for (; e; e = e.parentElement) if (indexOf.has(e)) return indexOf.get(e); return null };

    const alpha = color => color.includes('/') ? parseFloat(color.split('/')[1]) : color.startsWith('rgba') ? Number(color.match(/[\d.]+/g)[3]) : color === 'transparent' ? 0 : 1;
    const top = Array.from(document.querySelectorAll('header, [role=banner], #header')).find(e => isSeen(e) && !e.closest('main, article'));
    let header = null;
    if (top) {
        const own = rect(top), covers = e => { const r = rect(e); return r.width >= own.width * 0.9 && r.height >= own.height * 0.9 };
        const layers = [top, ...Array.from(top.querySelectorAll('*')).filter(e => isSeen(e) && covers(e))];
        for (let e = top.parentElement; e && e !== document.body && rect(e).height <= own.height * 1.5; e = e.parentElement) layers.push(e);
        const paints = layers.map(e => getComputedStyle(e)).map(s => s.backgroundImage !== 'none' ? 1 : alpha(s.backgroundColor));
        header = { box: box(top), position: getComputedStyle(top).position,
                   isTransparent: paints.some(p => p >= 0.9) ? false : paints.every(p => p <= 0.05) ? true : null };
    }

    const address = text => { try { const u = new URL(text, base); return (u.host + u.pathname).replace(/^www\./, '').replace(/\/$/, '') + u.search } catch { return '' } };
    const wanted = new Set(items.map(address));
    const name = e => e.tagName.toLowerCase() + (e.id ? '#' + e.id : '') + Array.from(e.classList).slice(0, 3).map(c => '.' + c).join('');
    const linksOf = e => (e.matches('a[href]') ? [e] : []).concat(Array.from(e.querySelectorAll('a[href]')));
    const lists = [];
    for (const parent of document.body ? document.body.querySelectorAll('*') : []) {
        if (lists.length >= 30) break;
        if (parent.children.length < 2 || parent.namespaceURI !== document.body.namespaceURI || parent.closest('nav, header, footer')) continue;
        const groups = new Map();
        for (const child of parent.children) {
            const kind = child.tagName + '.' + (child.classList[0] || '');
            groups.set(kind, (groups.get(kind) || []).concat(child));
        }
        for (const group of groups.values()) {
            const all = group.filter(e => isSeen(e) && rect(e).width >= 80 && rect(e).height >= 40);
            if (all.length < 2) continue;
            const isCollection = all.filter(e => linksOf(e).some(a => wanted.has(address(a.getAttribute('href'))))).length * 2 >= all.length;
            const first = all.map(rect).find(r => r.left > -8 && r.right < innerWidth + 8);
            if (!first) continue;
            const row = new Map();
            for (const r of all.map(rect)) {
                const shared = Math.min(r.bottom, first.bottom) - Math.max(r.top, first.top);
                if (r.left > -8 && r.right < innerWidth + 8 && shared > Math.min(r.height, first.height) / 2) row.set(Math.round(r.left / 4), r);
            }
            const columns = row.size, e = all[0];
            // The columns of a page are not a list, and neither are sections one under the other.
            const isGrid = /^(sqs-)?(row|col)/.test(e.classList[0] || '') || e.classList.contains('sqs-block') || ['TR', 'TD', 'TH', 'COL'].includes(e.tagName);
            const isRich = all.every(e => e.matches('a, img, figure') || e.querySelector('a[href], img'));
            if (!isCollection && (isGrid || !isRich || (columns < 2 && e.tagName !== 'ARTICLE'))) continue;
            const sorted = Array.from(row.values()).sort((a, b) => a.left - b.left);
            lists.push({ selector: name(parent), item: name(e), items: all.length, columns, isCollection, box: box(parent), itemWidth: round(first.width),
                         gap: sorted.length > 1 ? round(sorted[1].left - sorted[0].right) : null, block: blockOf(parent) });
        }
    }

    const generic = /^(serif|sans-serif|monospace|cursive|fantasy|math|emoji|fangsong|system-ui|ui-[a-z-]+|-apple-system.*|-webkit-.*|blinkmacsystemfont)$/i;
    const bare = text => text.trim().replace(/^["']|["']$/g, '');
    const used = new Map(), texts = document.createTreeWalker(document.body || document, NodeFilter.SHOW_TEXT), visited = new Set();
    for (let t = texts.nextNode(); t; t = texts.nextNode()) {
        const e = t.parentElement;
        if (!e || visited.has(e) || !t.data.trim()) continue;
        visited.add(e);
        if (['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE'].includes(e.tagName) || !isSeen(e)) continue;
        const style = getComputedStyle(e), family = bare((style.fontFamily.match(/"[^"]*"|'[^']*'|[^,]+/) || [''])[0]);
        if (!family || generic.test(family)) continue;
        used.set(family, (used.get(family) || new Set()).add(style.fontWeight));
    }
    const pen = document.createElement('canvas').getContext('2d');
    const width = font => { pen.font = '72px ' + font; return pen.measureText('mmmMMMwwwiiillI0O&@gjQ').width };
    const loaded = new Set(Array.from(document.fonts).filter(f => f.status === 'loaded').map(f => bare(f.family).toLowerCase()));
    const fonts = Array.from(used).sort((a, b) => a[0] < b[0] ? -1 : 1).map(([family, weights]) => ({
        family, weights: Array.from(weights).sort(),
        // A font that is not there gives way to the next one in the list, whichever it is.
        state: loaded.has(family.toLowerCase()) ? 'loaded'
            : ['serif', 'sans-serif', 'monospace'].some(g => width(`"${family.replace(/["\\]/g, '')}", ${g}`) !== width(g)) ? 'on-this-mac' : 'missing' }));

    return JSON.stringify({ width: innerWidth, height: Math.max(document.documentElement.scrollHeight, document.body ? document.body.scrollHeight : 0),
                            header, blocks, lists, fonts });
    """#

    /// The rules of every style sheet that match an element of the page, as it was sent or as its scripts left it.
    /// The sheets come as text (`sheets`, by file name): WebKit does not let a local page read another file's rules.
    static let styles = #"""
    const pages = [document, new DOMParser().parseFromString(html, 'text/html')];
    const state = '(?<!\\\\)::?(?:hover|active|focus-visible|focus-within|focus|visited|link|any-link|target|checked|indeterminate|disabled|enabled|invalid|valid|placeholder-shown|autofill|open|popover-open|modal|fullscreen|playing|paused|before|after|first-line|first-letter)(?![\\w-])';
    const answers = new Map();
    const matches = selector => {
        if (answers.has(selector)) return answers.get(selector);
        // What depends on the visitor is taken as true: a link has its rule also while nobody is over it.
        let text = selector.replace(new RegExp(`:not\\([^()]*${state}[^()]*\\)`, 'gi'), '').replace(new RegExp(state, 'gi'), '')
            .replace(/(?<!\\)::[\w-]+(\([^)]*\))?/g, '').replace(/:(is|where|not|has)\(\s*\)/gi, '').trim();
        if (!text || /[>+~]$/.test(text)) text += ' *';
        let answer = true;
        // A selector that cannot be tried is kept.
        try { answer = pages.some(page => page.querySelector(text)) } catch {}
        answers.set(selector, answer);
        return answer;
    };
    const split = list => {
        const parts = []; let depth = 0, quote = '', start = 0;
        for (let i = 0; i < list.length; i++) {
            const c = list[i];
            if (c === '\\') { i++; continue }
            if (quote) { if (c === quote) quote = ''; continue }
            if (c === '"' || c === "'") quote = c;
            else if (c === '(' || c === '[') depth++;
            else if (c === ')' || c === ']') depth--;
            else if (c === ',' && !depth) { parts.push(list.slice(start, i).trim()); start = i + 1 }
        }
        return parts.concat(list.slice(start).trim());
    };
    const file = address => sheets[String(address).split('/').pop()] || '';
    // `@import` does not work in a sheet made from text.
    const expand = (text, depth) => !/@import/i.test(text) ? text : text.replace(/\/\*[^]*?\*\//g, '')
        .replace(/@import\s+(?:url\(\s*)?["']?([^"')\s;]+)["']?\s*\)?([^;]*);/gi, (_, address, media) => {
            const inside = depth < 8 ? expand(file(address), depth + 1) : '';
            return media.trim() && !/layer|supports/i.test(media) ? `@media ${media.trim()} {${inside}}` : inside;
        });
    const read = text => { const sheet = new CSSStyleSheet(); sheet.replaceSync(expand(text, 0)); return Array.from(sheet.cssRules) };
    const faces = [], frames = [];
    const keep = rules => {
        const out = [];
        for (const rule of rules) {
            if (rule instanceof CSSStyleRule) {
                const selectors = split(rule.selectorText).filter(matches);
                if (!selectors.length) continue;
                if (rule.cssRules && rule.cssRules.length) out.push(rule.cssText);
                else if (rule.style.length) out.push(`${selectors.join(', ')} { ${rule.style.cssText} }`);
            }
            else if (rule instanceof CSSFontFaceRule) faces.push([rule.style.getPropertyValue('font-family').trim().replace(/^["']|["']$/g, ''), rule.cssText]);
            else if (rule instanceof CSSKeyframesRule) frames.push([rule.name, rule.cssText]);
            else if (rule instanceof CSSImportRule) out.push(...keep(read(file(rule.href))));
            else if (rule.cssRules) {
                if (rule instanceof CSSMediaRule && rule.media.mediaText === 'print') continue;
                const inside = keep(Array.from(rule.cssRules));
                if (inside.length) out.push(`${rule.cssText.slice(0, rule.cssText.indexOf('{')).trim()} {\n${inside.join('\n')}\n}`);
            }
            else if (rule.cssText) out.push(rule.cssText);
        }
        return out;
    };
    const out = [];
    for (const sheet of document.styleSheets) {
        if (sheet.ownerNode && sheet.ownerNode.hasAttribute && sheet.ownerNode.hasAttribute(mark)) continue;
        if (sheet.media.mediaText === 'print') continue;
        const inside = keep(sheet.href ? read(file(sheet.href)) : Array.from(sheet.cssRules));
        const media = sheet.media.mediaText;
        if (inside.length) out.push(media && media !== 'all' ? `@media ${media} {\n${inside.join('\n')}\n}` : inside.join('\n'));
    }
    const text = out.join('\n'), low = text.toLowerCase();
    const named = (list, place) => list.filter(([name]) => place.includes(name.toLowerCase())).map(entry => entry[1]);
    return [...named(faces, low), text, ...named(frames, low)].join('\n');
    """#
}
