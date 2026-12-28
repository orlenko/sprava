// The remote pages (docs/remote.md sections 3 and 4): what is open in every binder, the briefs, the binders, a
// binder's to-dos, its conversation with Claude, the cards that wait and its documents. Everything goes to the Mac as a JSON POST from this page, by `fetch`: with the door's
// `no-referrer` policy a form would name its origin as `null` and be refused.
//
// A binder is named by the id the Mac gives it (b1, b2, ...); no folder path is ever in this page's address.
// Every string from the Mac is put into the page as text, never as markup.
'use strict';

// A turn's reply as the Mac keeps it: one JSON object as text, {"answer", "citations", "task", "draft"}
// (`ClaudeBinderReply`). What a page shows of it, or null for text in any other shape. It touches nothing of the
// page, and stands outside the rest so the tests run it on what the runtime writes.
function replyData(raw) {
    let data = null;
    try { data = JSON.parse(raw); } catch (error) { return null; }
    if (!data || typeof data !== 'object' || Array.isArray(data) || typeof data.answer !== 'string') return null;
    const words = (value) => (typeof value === 'string' ? value : '');
    // A day that is in the calendar, or none: the Mac refuses any other.
    const dayOf = (text) => {
        const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(text);
        if (!match) return '';
        const date = new Date(Date.UTC(Number(match[1]), Number(match[2]) - 1, Number(match[3])));
        return date.getUTCMonth() === Number(match[2]) - 1 && date.getUTCDate() === Number(match[3]) ? text : '';
    };
    const sources = (Array.isArray(data.citations) ? data.citations : [])
        .filter((source) => source && typeof source.path === 'string')
        .map((source) => source.path + (Number.isInteger(source.page) ? ', page ' + source.page : ''));
    const task = data.task && typeof data.task === 'object' ? data.task : null;
    const draft = data.draft && typeof data.draft === 'object' ? data.draft : null;
    return {
        answer: data.answer,
        sources,
        task: task && words(task.title).trim() ? {
            title: words(task.title).trim(), details: words(task.details),
            due: dayOf(words(task.due)),
            priority: ['high', 'low'].includes(task.priority) ? task.priority : 'normal',
        } : null,
        draft: draft && words(draft.to) ? {
            to: draft.to, subject: words(draft.subject), body: words(draft.body), grounded: draft.recipient_in_sources === true,
        } : null,
    };
}

// Text as a search compares it: without accents or capitals.
function fold(text) { return String(text).normalize('NFD').replace(/\p{M}+/gu, '').toLowerCase(); }

// Whether a to-do passes the filters of the page that lists every binder's, as the app's To-dos page applies them:
// every word typed is in its title, its binder's name, its id, a #tag or a context; high priority only; and the
// place the person is at. A to-do that names no place, or `@anywhere`, can be done at any.
function todoMatches(item, binder, filter) {
    const strings = (list) => (Array.isArray(list) ? list.filter((value) => typeof value === 'string') : []);
    if (filter.high && item.priority !== 'high') return false;
    const contexts = strings(item.contexts);
    if (filter.context && contexts.length && !contexts.includes(filter.context) && !contexts.includes('@anywhere')) return false;
    const words = fold(filter.query || '').split(/\s+/).filter(Boolean);
    if (!words.length) return true;
    const fields = [item.title, binder, item.id].filter((value) => typeof value === 'string' || typeof value === 'number');
    const hay = fold(fields.concat(strings(item.tags).map((tag) => '#' + tag), contexts).join('\n'));
    return words.every((word) => hay.includes(word));
}

// The places the row that adds a to-do offers: the ones open to-dos name, and the one the person already picked for
// the to-do being typed. That one may be on no other to-do by now (the last one there was just checked off), and it
// is still the place the person chose.
function placeChoices(contexts, picked) {
    const places = (Array.isArray(contexts) ? contexts : []).filter((place) => typeof place === 'string' && place);
    return typeof picked === 'string' && picked && !places.includes(picked) ? places.concat(picked) : places;
}

// ---- Files for a binder: what is decided without the page ----

// The most files one drop brings, and their size together, as in the app. One file's own limit is the Mac's to say.
const mostFiles = 200, mostBytes = 2 * 1024 * 1024 * 1024;

// How large the next part of a file is, from how long the last one took: large on a fast connection, small on a
// slow one, where the door gives a request 30 seconds to arrive.
function nextPart(bytes, ms) {
    if (ms < 1500) return Math.min(bytes * 2, 4 * 1024 * 1024);
    if (ms > 6000) return Math.max(Math.floor(bytes / 2), 64 * 1024);
    return bytes;
}

// What a paste is for: 'files' go to the binder, 'text' is kept there as a file, and 'none' is left to the browser.
// `images`: every file on the clipboard is a picture. `words`: the clipboard also holds formatted text with words
// in it, of which an office app adds a picture. `editing`: the person is writing, so text is that text's own.
// Plain text pasted anywhere else is not kept: a password manager's copy looks the same.
function pasteKind(files, images, words, editing) {
    if (files > 0 && !(images && words)) return 'files';
    return words && !editing ? 'text' : 'none';
}

// What one drop came to, in the app's words.
function addedReport(added, held) {
    const lines = [];
    if (added.length) {
        lines.push('Added to intake: ' + added.slice(0, 5).join(', ') + (added.length > 5 ? ' and ' + (added.length - 5) + ' more' : '')
            + '. Each becomes a card to file within a minute.');
    }
    for (const [name, reason] of held.slice(0, 5)) lines.push('Not added: ' + name + ', ' + String(reason).replace(/\.$/, '') + '.');
    if (held.length > 5) lines.push((held.length - 5) + ' more not added.');
    return lines.join('\n');
}

// A message with files named in it: one path in quotes on a line, as the app does it.
function withMentions(text, paths) {
    const lines = paths.filter((path) => path && !/[\r\n]/.test(path)).map((path) => '"' + path + '"');
    return lines.length ? text + (text === '' || text.endsWith('\n') ? '' : '\n') + lines.join('\n') + '\n' : text;
}

// What is left in the message box once a message went: nothing when the box still holds that message, else all the
// person wrote since; then the files named meanwhile.
function afterSending(now, sent, named) { return withMentions(now === sent ? '' : now, named); }

// ---- Building the page ----

function h(tag, props, ...children) {
    const node = document.createElement(tag);
    for (const [key, value] of Object.entries(props || {})) {
        if (value === undefined || value === null || value === false) continue;
        if (key === 'class') node.className = value;
        else if (key === 'text') node.textContent = value;
        else if (key.startsWith('on')) node.addEventListener(key.slice(2), value);
        else node.setAttribute(key, value === true ? '' : value);
    }
    for (const child of children.flat()) {
        if (child === undefined || child === null || child === false) continue;
        node.append(child instanceof Node ? child : document.createTextNode(String(child)));
    }
    return node;
}

// ---- Text as paragraphs, headings, lists, tables and code ----
//
// What it reads is a reply of Claude's or a document's text, and a document comes from files a binder was sent. So
// nothing here may take long on any text, here or in the browser that lays the result out: a line is read by plain
// code that goes over it once; the one pattern (`inline`) is bounded by its own counts and is given no more than
// two lines' length at a time; no line over `longestLine` is read for form at all; and a text is formed only
// until it has taken `longestRender` or made `mostNodes` elements, the rest of it being shown as it is. Every
// loop that makes elements asks `formSpent`. Text only: nothing in it becomes markup.

// The longest line read for headings, lists, links and the rest. A longer one is shown as it is.
const longestLine = 10000;
// How long forming a text may take, in milliseconds, before the rest of it is shown as it is.
const longestRender = 300;
// The most elements one text is formed into: a table of a million cells is built fast and laid out very slowly.
const mostNodes = 20000;
// The most cells in one row of a table; what is past them stays in the last one.
const mostCells = 50;
// For the text being formed now: when it has taken its time, and the elements it may still make.
let formUntil = 0, formLeft = 0;
function formSpent() { return formLeft <= 0 || Date.now() > formUntil; }

// A bare address without the full stops and commas after it, which end the sentence, not the address. Read from
// the end, letter by letter.
function bareAddress(text) {
    let end = text.length;
    while (end > 0 && '.,;:!?'.includes(text[end - 1])) end -= 1;
    return text.slice(0, end);
}

// Whether a line is the row of dashes under a table's heads: nothing but dashes, colons, bars and spaces, and at
// least one dash.
function isTableRule(line) {
    if (typeof line !== 'string' || !line.includes('-')) return false;
    for (let i = 0; i < line.length; i += 1) { if (!' \t:|-'.includes(line[i])) return false; }
    return true;
}

// What a line is, read from its start by plain code: a heading with its level, an item of a list, a rule, or null
// for a line of a paragraph.
function lineKind(line) {
    const blank = (letter) => letter !== undefined && /\s/.test(letter);
    let i = 0;
    while (i < 7 && line[i] === '#') i += 1;
    if (i >= 1 && i <= 6 && blank(line[i])) return { kind: 'heading', level: i, text: line.slice(i).trim() };
    let start = 0;
    while (start < line.length && blank(line[start])) start += 1;
    const first = line[start];
    if (first === '-' || first === '*' || first === '_') {
        let end = start;
        while (end < line.length && line[end] === first) end += 1;
        let rest = end;
        while (rest < line.length && blank(line[rest])) rest += 1;
        if (end - start >= 3 && rest === line.length) return { kind: 'rule' };
    }
    if ((first === '-' || first === '*') && blank(line[start + 1])) return { kind: 'bullet', text: line.slice(start + 2).trim() };
    let digits = start;
    while (digits < line.length && digits - start < 10 && line[digits] >= '0' && line[digits] <= '9') digits += 1;
    if (digits > start && (line[digits] === '.' || line[digits] === ')') && blank(line[digits + 1])) {
        return { kind: 'numbered', text: line.slice(digits + 2).trim() };
    }
    return null;
}

function prose(text) {
    const out = h('div', { class: 'reply' });
    // By every line end there is, so that no line holds one.
    const lines = String(text || '').split(/\r\n|[\n\r\u2028\u2029]/);
    formUntil = Date.now() + longestRender;
    formLeft = mostNodes;
    let list = null, paragraph = [];
    const flush = () => { if (paragraph.length) { formLeft -= 1; out.append(h('p', {}, inline(paragraph.join('\n')))); paragraph = []; } };
    for (let i = 0; i < lines.length; i += 1) {
        const line = lines[i];
        if (formSpent()) { flush(); out.append(h('p', { class: 'rest', text: lines.slice(i).join('\n') })); return out; }
        if (line.trim() !== '') formLeft -= 1;
        if (line.startsWith('```')) {
            flush(); list = null;
            const code = [];
            for (i += 1; i < lines.length && !lines[i].startsWith('```'); i += 1) code.push(lines[i]);
            out.append(h('pre', { text: code.join('\n') }));
            continue;
        }
        if (line.length > longestLine) { flush(); list = null; out.append(h('p', { text: line })); continue; }
        const kind = lineKind(line);
        if (kind && kind.kind === 'heading') { flush(); list = null; out.append(h(kind.level < 3 ? 'h4' : 'h5', {}, inline(kind.text))); continue; }
        if (kind && kind.kind === 'rule') { flush(); list = null; out.append(h('hr', {})); continue; }
        if (line.startsWith('>')) {
            flush(); list = null;
            const quoted = [];
            for (; i < lines.length && lines[i].startsWith('>'); i += 1) quoted.push(lines[i].slice(lines[i][1] === ' ' ? 2 : 1));
            i -= 1;
            out.append(h('blockquote', {}, inline(quoted.join('\n'))));
            continue;
        }
        // A table: a row of cells, then the row of dashes under its heads.
        if (line.trim().startsWith('|') && isTableRule(lines[i + 1])) {
            flush(); list = null;
            const cells = (row) => {
                const inner = row.trim();
                const all = inner.slice(inner.startsWith('|') ? 1 : 0, inner.endsWith('|') && inner.length > 1 ? -1 : undefined).split('|');
                if (all.length > mostCells) all.splice(mostCells - 1, all.length, all.slice(mostCells - 1).join('|'));
                formLeft -= all.length + 1;
                return all.map((cell) => cell.trim());
            };
            const table = h('table', {}, h('tr', {}, cells(line).map((cell) => h('th', {}, inline(cell)))));
            // The table ends at a row too long to read or when the text has had its time or its elements: the rows
            // left are then lines like any other, and are shown as they are.
            for (i += 2; i < lines.length && lines[i].length <= longestLine && !formSpent() && lines[i].trim().startsWith('|'); i += 1) {
                table.append(h('tr', {}, cells(lines[i]).map((cell) => h('td', {}, inline(cell)))));
            }
            i -= 1;
            out.append(h('div', { class: 'scroll' }, table));
            continue;
        }
        if (kind) {
            flush();
            const tag = kind.kind === 'bullet' ? 'UL' : 'OL';
            if (!list || list.tagName !== tag) { list = h(tag.toLowerCase(), {}); out.append(list); }
            list.append(h('li', {}, inline(kind.text)));
            continue;
        }
        list = null;
        if (line.trim() === '') flush(); else paragraph.push(line);
    }
    flush();
    return out;
}

function inline(text) {
    // A paragraph, a quotation or a table's cell of any length comes here: past two lines' length, or when the
    // text has had its time or its elements, it is shown as it is.
    if (text.length > 2 * longestLine || formSpent()) return [text];
    const nodes = [];
    const pattern = /`([^`\n]{1,2000})`|\*\*([^*\n]{1,2000})\*\*|\[([^\]\n]{1,300})\]\((https?:\/\/[^\s)]{1,2000})\)|(https?:\/\/[^\s<>)]+)|(^|[^\w*])\*([^*\s][^*\n]{0,2000}?)\*(?![\w*])/g;
    let last = 0, match;
    while ((match = pattern.exec(text)) !== null) {
        if (match.index > last) nodes.push(text.slice(last, match.index));
        if (match[1] !== undefined) nodes.push(h('code', { text: match[1] }));
        else if (match[2] !== undefined) nodes.push(h('strong', { text: match[2] }));
        // The letter before the star is part of the match, since older Safari has no look-behind: it stays text.
        else if (match[7] !== undefined) nodes.push(match[6], h('em', { text: match[7] }));
        else {
            const bare = match[5] === undefined ? '' : bareAddress(match[5]);
            if (match[5] !== undefined) pattern.lastIndex -= match[5].length - bare.length;
            nodes.push(h('a', { href: match[4] || bare, rel: 'noreferrer noopener', target: '_blank', text: match[3] || bare }));
        }
        last = pattern.lastIndex;
    }
    if (last < text.length) nodes.push(text.slice(last));
    formLeft -= nodes.length;
    return nodes;
}

(() => {
    const app = document.getElementById('app');
    const pollEvery = 1500;
    const settled = ['replied', 'interrupted', 'failed'];
    // Raised by every change of view, so an answer or a timer that belongs to an earlier view does nothing.
    let view = 0;
    // What the person typed and has not sent yet, by binder: a new to-do, and a message. A view is drawn again
    // after every change and on every visit, and what was typed must still be there.
    const newTodos = new Map();
    const messages = new Map();
    // The page of every binder's to-dos: its filters, the groups shut, and the binder a new to-do goes to.
    const filter = { query: '', high: false, context: '' };
    const shut = new Set();
    // The files on their way to each binder, and what came of the last ones. It outlives the views: a person may look
    // at another page while a large file is sent.
    const adding = new Map();
    // The files named for a binder's next message while one is on its way, by binder.
    const naming = new Map();
    // The message box on the page now, so a file named in the message shows there.
    let writing = null;
    // The turns whose suggested to-do was added from this page, so its button is not offered twice.
    const addedFrom = new Set();

    class SignedOut extends Error {}
    // The request may or may not have reached the Mac.
    class NoAnswer extends Error {}
    const noAnswer = 'The Mac did not answer. Check that it is awake and that Tailscale is on here.';

    function post(path, body) {
        return fetch(path, {
            method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
            credentials: 'same-origin', cache: 'no-store',
        });
    }

    async function ask(command, fields) {
        let response;
        try {
            response = await post('/api/ask', Object.assign({ command }, fields));
        } catch (error) {
            throw new NoAnswer(noAnswer);
        }
        return answered(response);
    }

    async function answered(response) {
        if (response.status === 403) throw new SignedOut();
        // Too slow to arrive, or the runtime was not there for a moment (`tailscale serve` answers for it then).
        if ([408, 502, 503, 504].includes(response.status)) throw new NoAnswer(noAnswer);
        if (!response.ok) throw new Error('The Mac refused this request (' + response.status + ').');
        let answer;
        // An answer cut off on its way is no answer.
        try { answer = await response.json(); } catch (error) { throw new NoAnswer(noAnswer); }
        if (answer.ok !== true) throw new Error(typeof answer.error === 'string' ? answer.error : 'The Mac could not do that.');
        return answer;
    }

    function show(...nodes) { app.replaceChildren(...nodes.flat().filter(Boolean)); }

    function failure(error) {
        if (error instanceof SignedOut) return signInForm();
        return h('p', { class: 'problem', text: error.message || 'Something went wrong.' });
    }

    // A device that is not signed in: the code Sprava shows for a new device is typed here. A device with a camera
    // scans the same code as a link instead.
    function signInForm(problem) {
        const code = h('input', { type: 'text', class: 'code', placeholder: 'ABCDE-FGHJK', 'aria-label': 'Sign-in code',
            autocomplete: 'off', autocapitalize: 'characters', autocorrect: 'off', spellcheck: 'false', maxlength: '24' });
        const line = h('p', { class: 'problem', text: problem || '', hidden: !problem });
        const button = h('button', { class: 'main', type: 'submit', text: 'Sign In' });
        return h('div', {},
            h('p', { text: 'This device is not signed in.' }),
            h('p', { class: 'note', text: 'Get a code for it: in Sprava on the Mac, Settings › Remote › Sign In a Device; or on a device that is signed in, at the foot of its list of binders. Type the code here.' }),
            h('form', { class: 'add', onsubmit: async (event) => {
                event.preventDefault();
                if (!code.value.trim()) return;
                button.disabled = true;
                let response;
                try { response = await post('/api/sign-in', { key: code.value }); } catch (error) { response = null; }
                if (response && response.status === 204) { route(); return; }
                button.disabled = false;
                line.hidden = false;
                line.textContent = response ? 'That code did not work. A code signs in one device, once, within ten minutes, and only a device that is in your tailnet under your own login.'
                    : 'The Mac did not answer. Check that it is awake and that Tailscale is on here.';
            } }, code, button),
            line);
    }

    // ---- Dates ----

    function day(text) {
        const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(text || '');
        return match ? new Date(Number(match[1]), Number(match[2]) - 1, Number(match[3])) : null;
    }
    function dayWords(text) {
        const date = day(text);
        if (!date) return text || '';
        const sameYear = date.getFullYear() === new Date().getFullYear();
        return date.toLocaleDateString(undefined, { weekday: 'short', month: 'short', day: 'numeric', year: sameYear ? undefined : 'numeric' });
    }
    function nowUTC() { return new Date().toISOString().replace(/\.\d+Z$/, 'Z'); }
    function newID() {
        if (crypto.randomUUID) return crypto.randomUUID();
        const b = crypto.getRandomValues(new Uint8Array(16));
        b[6] = (b[6] & 0x0f) | 0x40; b[8] = (b[8] & 0x3f) | 0x80;
        const x = Array.from(b, (v) => v.toString(16).padStart(2, '0')).join('');
        return [x.slice(0, 8), x.slice(8, 12), x.slice(12, 16), x.slice(16, 20), x.slice(20)].join('-');
    }

    // ---- The list of binders ----

    const countWords = { overdue: 'overdue', today: 'today', next7: 'this week', nudge: 'to nudge' };

    // The top of the two pages that are about every binder.
    function home(tab) {
        const link = (key, words) => h('a', { href: '#/' + key, class: tab === key ? 'here' : null, text: words });
        return h('div', { class: 'head' }, h('h1', { text: 'Sprava' }), h('div', { class: 'tabs home' }, link('', 'To-dos'), link('briefs', 'Briefs'), link('binders', 'Binders')));
    }

    function shelfNotes(answer) {
        return [answer.unlisted > 0 ? h('p', { class: 'note', text: answer.unlisted === 1
            ? 'One binder was just added on the Mac and will be listed within a few minutes.'
            : answer.unlisted + ' binders were just added on the Mac and will be listed within a few minutes.' }) : null,
        answer.note ? h('p', { class: 'problem', text: answer.note }) : null];
    }

    async function binders(mine) {
        show(home('binders'), h('p', { class: 'note', text: 'Loading…' }));
        let answer;
        try { answer = await ask('binders'); } catch (error) { if (mine === view) show(home('binders'), failure(error)); return; }
        if (mine !== view) return;
        const rows = (answer.binders || []).map((binder) => {
            const counts = binder.counts || {};
            const chips = Object.keys(countWords).filter((key) => counts[key] > 0)
                .map((key) => h('span', { class: 'chip' + (key === 'overdue' ? ' late' : ''), text: counts[key] + ' ' + countWords[key] }));
            if (binder.cards > 0) chips.push(h('span', { class: 'chip cards', text: binder.cards + (binder.cards === 1 ? ' card' : ' cards') }));
            if (binder.archived) chips.push(h('span', { class: 'chip', text: 'archived' }));
            const part = (key, words) => h('a', { href: '#/' + binder.id + (key ? '/' + key : ''), text: words });
            return h('li', {}, h('div', { class: 'row' },
                h('a', { class: 'name', href: '#/' + binder.id, text: binder.name }),
                binder.description ? h('div', { class: 'about', text: binder.description }) : null,
                chips.length ? h('div', { class: 'chips' }, chips) : null,
                h('div', { class: 'parts' }, part('', 'To-dos'), part('talk', 'Talk'), part('cards', 'Cards'), part('docs', 'Docs'))));
        });
        show(home('binders'),
            rows.length ? h('ul', { class: 'list' }, rows) : h('p', { class: 'note', text: 'No binders are on the shelf yet.' }),
            shelfNotes(answer),
            h('p', { class: 'foot' }, h('a', { href: '#/device', text: 'Sign in another device' })));
    }

    // ---- A code for one more device ----

    function anotherDevice(mine) {
        const name = h('input', { type: 'text', placeholder: 'Its name, such as Work laptop', 'aria-label': 'Device name', autocomplete: 'off', maxlength: '64' });
        const button = h('button', { class: 'main', type: 'submit', text: 'Make a Code' });
        const out = h('div', {});
        show(h('div', { class: 'bar' }, h('div', { class: 'top' }, h('a', { href: '#/binders', text: '‹ Binders' }), h('h2', { text: 'Another device' }))),
            h('p', { class: 'note', text: 'For a device of yours that is in your tailnet under your own login. It will be able to do what this one can.' }),
            h('form', { class: 'add', onsubmit: async (event) => {
                event.preventDefault();
                button.disabled = true;
                try {
                    const made = await ask('new_device', { name: name.value });
                    if (mine !== view) return;
                    out.replaceChildren(
                        h('p', { class: 'bigcode', text: made.code }),
                        h('p', { text: 'On that device, with Tailscale on, open https://' + location.host + '/ and type this code. It works once, within ten minutes.' }));
                } catch (error) {
                    if (mine !== view) return;
                    out.replaceChildren(failure(error));
                }
                button.disabled = false;
            } }, name, button),
            out);
    }

    // ---- One binder: the bar every tab shares ----

    // `writable` is false for a binder that takes no files from here; until that is known, the Mac is asked.
    function bar(id, name, tab, cards, writable) {
        const link = (key, words) => h('a', { href: '#/' + id + (key ? '/' + key : ''), class: tab === key ? 'here' : null, text: words });
        return h('div', { class: 'bar' },
            h('div', { class: 'top' }, h('a', { href: '#/binders', text: '‹ Binders' }), h('h2', { text: name || '' }),
                writable === false ? null : picker(id, false, 'Add Files', 'quiet add-files')),
            h('div', { class: 'tabs' }, link('', 'To-dos'), link('talk', 'Talk'), link('cards', cards > 0 ? 'Cards (' + cards + ')' : 'Cards'), link('docs', 'Docs')),
            addingLine(id));
    }

    // ---- Files for a binder ----
    //
    // A file dropped on a binder's page, picked with its button, or pasted goes to that binder's `intake/`, as one
    // dropped on it in the app does. It is sent in parts, one file after another, and a part that got no answer is
    // sent again: the Mac says how much it has.

    class Stopped extends Error {}

    function filesOf(id) {
        if (!adding.has(id)) adding.set(id, { waiting: [], running: false, stop: false, line: '', report: '', problem: false, node: null });
        return adding.get(id);
    }

    function addingLine(id) {
        const node = h('div', { class: 'adding', role: 'status' });
        filesOf(id).node = node;
        drawAdding(id);
        return node;
    }

    function drawAdding(id) {
        const now = filesOf(id);
        if (!now.node) return;
        const line = (text, problem, button) => h('div', { class: 'flash' + (problem ? ' problem' : '') }, h('span', { class: 'lines', text }), button);
        now.node.replaceChildren(...[
            now.running ? line(now.line, false, h('button', { class: 'quiet', type: 'button', text: 'Stop', disabled: now.stop,
                onclick: () => { now.stop = true; drawAdding(id); } })) : null,
            now.report ? line(now.report, now.problem, h('button', { class: 'quiet', type: 'button', text: 'Dismiss',
                onclick: () => { now.report = ''; drawAdding(id); } })) : null,
        ].filter(Boolean));
    }

    function picker(id, mention, words, look) {
        const input = h('input', { type: 'file', multiple: true, hidden: true, onchange: () => {
            addFiles(id, Array.from(input.files, (file) => ({ file, name: file.name })), [], mention);
            input.value = '';
        } });
        return [input, h('button', { class: look, type: 'button', text: words, onclick: () => input.click() })];
    }

    // One drop, pick or paste: `files` are {file, name}, `held` what was already found not to be a file to take.
    function addFiles(id, files, held, mention) {
        const now = filesOf(id);
        if (!files.length && !held.length) return;
        const total = files.reduce((sum, one) => sum + one.file.size, 0);
        if (files.length > mostFiles || total > mostBytes) {
            now.report = 'Nothing was added: this drop has ' + files.length + ' files, ' + size(total) + '. One drop takes at most ' + mostFiles + ' files and 2 GB.';
            now.problem = true;
            drawAdding(id);
            return;
        }
        now.waiting.push(...files.map((one) => Object.assign({ mention }, one)));
        if (now.running) { now.held.push(...held); drawAdding(id); return; }
        now.report = '';
        now.held = held;
        sendAll(id);
    }

    async function sendAll(id) {
        const now = filesOf(id), added = [];
        now.running = true;
        now.stop = false;
        let done = 0;
        while (now.waiting.length) {
            const one = now.waiting.shift();
            done += 1;
            const count = done + now.waiting.length;
            const progress = (sent) => {
                now.line = 'Adding ' + (count > 1 ? done + ' of ' + count + ': ' : '') + one.name
                    + (one.file.size > 0 ? ' · ' + Math.floor(100 * sent / one.file.size) + '%' : '');
                drawAdding(id);
            };
            progress(0);
            try {
                if (now.stop) throw new Stopped();
                const path = await sendFile(id, one, now, progress);
                added.push(path.split('/').pop());
                if (one.mention) mention(id, [path]);
            } catch (error) {
                if (error instanceof Stopped) {
                    now.held.push([one.name, 'you stopped it'], ...now.waiting.map((left) => [left.name, 'you stopped it']));
                    now.waiting = [];
                } else if (error instanceof SignedOut) {
                    now.held.push([one.name, 'this device is no longer signed in'], ...now.waiting.map((left) => [left.name, 'this device is no longer signed in']));
                    now.waiting = [];
                } else {
                    now.held.push([one.name, error.message || 'it could not be sent']);
                }
            }
        }
        now.running = false;
        now.report = addedReport(added, now.held);
        now.problem = now.held.length > 0;
        drawAdding(id);
    }

    // Asks again when no answer came. Only for the steps of a file, each of which the Mac may be asked twice.
    async function persist(now, step) {
        for (let tries = 0; ; tries += 1) {
            try { return await step(); } catch (error) {
                if (!(error instanceof NoAnswer) || tries >= 5) throw error;
                await new Promise((resolve) => setTimeout(resolve, 1000 * Math.min(2 ** tries, 15)));
                if (now.stop) throw new Stopped();
            }
        }
    }

    // Sends one file whole, and answers where it is in the binder.
    async function sendFile(id, one, now, progress) {
        const upload = newID();
        await persist(now, () => ask('upload_start', { binder: id, upload, name: one.name, size: one.file.size }));
        let sent = 0, bytes = 512 * 1024;
        try {
            while (sent < one.file.size) {
                if (now.stop) throw new Stopped();
                const from = sent;
                let data;
                try { data = await one.file.slice(from, from + bytes).arrayBuffer(); } catch (error) { data = null; }
                if (!data || !data.byteLength) throw new Error('it could not be read here');
                const began = Date.now();
                let answer;
                try { answer = await sendPart(upload, from, data); } catch (error) {
                    if (!(error instanceof NoAnswer)) throw error;
                    // It may have been too much for the time there is: the next try is smaller.
                    bytes = nextPart(bytes, Infinity);
                    now.misses = (now.misses || 0) + 1;
                    if (now.misses > 6) throw error;
                    await new Promise((resolve) => setTimeout(resolve, 1000 * Math.min(2 ** now.misses, 15)));
                    continue;
                }
                now.misses = 0;
                sent = answer.received;
                bytes = nextPart(bytes, Date.now() - began);
                progress(sent);
            }
            const answer = await persist(now, () => ask('upload_finish', { upload }));
            return answer.path;
        } catch (error) {
            now.misses = 0;
            ask('upload_cancel', { upload }).catch(() => {});
            throw error;
        }
    }

    async function sendPart(upload, from, data) {
        let response;
        try {
            response = await fetch('/api/part', {
                method: 'POST', headers: { 'Content-Type': 'application/octet-stream', 'X-Sprava-Upload': upload, 'X-Sprava-Offset': String(from) },
                body: data, credentials: 'same-origin', cache: 'no-store',
            });
        } catch (error) { throw new NoAnswer(noAnswer); }
        return answered(response);
    }

    function mention(id, paths) {
        if (naming.has(id)) { naming.get(id).push(...paths); return; }
        const text = withMentions(messages.get(id) || '', paths);
        messages.set(id, text);
        if (writing && writing.id === id) { writing.box.value = text; writing.box.scrollTop = writing.box.scrollHeight; }
    }

    // ---- Dropping and pasting ----

    // The binder of the page shown, or null on a page that is about every binder.
    function here() {
        const match = /^#\/(b[1-9][0-9]{0,8})(?:\/|$)/.exec(location.hash);
        return match && filesOf(match[1]).node && filesOf(match[1]).node.isConnected ? match[1] : null;
    }
    const isEditable = (node) => node instanceof Element && Boolean(node.closest('textarea, input, select'));
    const overMessage = (node) => Boolean(writing && writing.box.isConnected && node instanceof Node && writing.box.closest('.composer').contains(node));
    // A drag that began on this page is the page's own text or a link of it: nothing new for the binder.
    let ownDrag = false;
    const brings = (event, kind) => Array.from(event.dataTransfer ? event.dataTransfer.types : []).includes(kind);
    const takes = (event) => !ownDrag && (brings(event, 'Files') || (!isEditable(event.target) && (brings(event, 'text/html') || brings(event, 'text/plain'))));

    function marked(words) {
        const old = document.querySelector('.dropping');
        if (!words) { if (old) old.remove(); return; }
        if (old) { old.firstChild.textContent = words; return; }
        document.body.append(h('div', { class: 'dropping' }, h('span', { text: words })));
    }

    function stamp() {
        const now = new Date(), two = (number) => String(number).padStart(2, '0');
        return now.getFullYear() + '-' + two(now.getMonth() + 1) + '-' + two(now.getDate()) + ' ' + two(now.getHours()) + '.' + two(now.getMinutes()) + '.' + two(now.getSeconds());
    }
    // Text kept as one file, as the app keeps it: with its formatting when there is some.
    function textFile(verb, html, plain) {
        const name = verb + ' text ' + stamp() + (html ? '.html' : '.txt');
        return { name, file: new File([html ? '<!doctype html><meta charset="utf-8">\n' + html : plain], name) };
    }

    // The files of a drop; a folder gives its plain files, one level deep, as in the app. The entries are read from
    // the drop at once: the browser empties it when the event is over.
    async function dropped(transfer) {
        const files = [], held = [];
        const entries = Array.from(transfer.items || []).filter((item) => item.kind === 'file')
            .map((item) => ({ entry: item.webkitGetAsEntry ? item.webkitGetAsEntry() : null, file: item.getAsFile() }));
        for (const { entry, file } of entries) {
            if (!entry || !entry.isDirectory) { if (file) files.push({ file, name: file.name }); continue; }
            try {
                const reader = entry.createReader(), inside = [];
                // A folder is read some entries at a time, until none are left.
                for (;;) {
                    const some = await new Promise((resolve, reject) => reader.readEntries(resolve, reject));
                    if (!some.length) break;
                    inside.push(...some);
                    if (inside.length > 10000) break;
                }
                inside.sort((a, b) => (a.name < b.name ? -1 : 1));
                for (const child of inside) {
                    if (child.name.startsWith('.')) continue;
                    if (!child.isFile) { held.push([entry.name + '/' + child.name, 'only plain files one level inside a folder are taken']); continue; }
                    files.push({ name: child.name, file: await new Promise((resolve, reject) => child.file(resolve, reject)) });
                }
            } catch (error) { held.push([entry.name, 'the folder could not be read']); }
        }
        return { files, held };
    }

    window.addEventListener('dragstart', () => { ownDrag = true; });
    window.addEventListener('dragend', () => { ownDrag = false; });
    window.addEventListener('dragover', (event) => {
        if (!takes(event)) return;
        // Always taken from the browser, which would open the file in place of this page.
        event.preventDefault();
        const id = here();
        event.dataTransfer.dropEffect = id ? 'copy' : 'none';
        marked(!id ? '' : overMessage(event.target) && brings(event, 'Files') ? 'Release to add to intake and to your message' : 'Release to add to this binder’s intake');
    });
    window.addEventListener('dragleave', (event) => { if (!event.relatedTarget) marked(''); });
    window.addEventListener('drop', async (event) => {
        marked('');
        if (!takes(event)) { ownDrag = false; return; }
        event.preventDefault();
        const id = here();
        if (!id) return;
        if (!brings(event, 'Files')) {
            const html = event.dataTransfer.getData('text/html'), plain = event.dataTransfer.getData('text/plain');
            if (html || plain) addFiles(id, [textFile('Dropped', html, plain)], [], false);
            return;
        }
        const mentioned = overMessage(event.target);
        const { files, held } = await dropped(event.dataTransfer);
        addFiles(id, files, held, mentioned);
    });
    window.addEventListener('paste', (event) => {
        const id = here();
        if (!id || !event.clipboardData) return;
        const files = Array.from(event.clipboardData.files), html = event.clipboardData.getData('text/html');
        const words = Boolean(html && new DOMParser().parseFromString(html, 'text/html').body.textContent.trim());
        const kind = pasteKind(files.length, files.every((file) => file.type.startsWith('image/')), words, isEditable(event.target));
        if (kind === 'none') return;
        event.preventDefault();
        if (kind === 'text') { addFiles(id, [textFile('Pasted', html, '')], [], false); return; }
        // A picture that was never a file has a name of the browser's: it gets one that says what it is and when it came.
        const named = files.map((file) => ({ file, name: /^image\.[a-z]+$/i.test(file.name) ? 'Pasted image ' + stamp() + file.name.slice(5) : file.name }));
        addFiles(id, named, [], overMessage(event.target));
    });
    window.addEventListener('beforeunload', (event) => {
        if (Array.from(adding.values()).some((one) => one.running)) event.preventDefault();
    });

    // ---- To-dos ----

    // One change to a binder's to-dos, then the view drawn again with what happened and its Undo. `sent` is what
    // the form held when a to-do was added, so only that to-do leaves the form; words typed since stay.
    function changer(id, form, mine, reload) {
        return async (op, args, words, sent) => {
            try {
                const done = await ask('apply', { binder: id, op, args });
                const typed = newTodos.get(form);
                if (sent && typed && typed.title === sent.title && typed.due === sent.due) newTodos.set(form, Object.assign({}, typed, { title: '', due: '', priority: 'normal', context: '' }));
                if (mine !== view) return;
                const line = done.next_due ? words + ' Next: ' + dayWords(done.next_due) + '.' : words;
                await reload(done.op ? { line, op: done.op, binder: id } : { line });
            } catch (error) {
                if (mine === view) await reload({ line: error instanceof SignedOut ? 'This device is no longer signed in.' : error.message, problem: true });
            }
        };
    }

    function flashLine(flash, mine, reload) {
        return h('div', { class: 'flash' + (flash.problem ? ' problem' : '') }, h('span', { text: flash.line }),
            flash.op ? h('button', { class: 'quiet', text: 'Undo', onclick: async (event) => {
                event.target.disabled = true;
                try { await ask('undo', { binder: flash.binder, op_id: flash.op }); if (mine === view) await reload({ line: 'Undone.' }); }
                catch (error) { if (mine === view) await reload({ line: error.message, problem: true }); }
            } }) : null);
    }

    // The row a to-do is added with. `more` are the fields the page of every binder adds: the priority, the place
    // and the binder it goes to.
    function addForm(form, more, add) {
        const typed = newTodos.get(form) || { title: '', due: '' };
        const title = h('input', { type: 'text', placeholder: 'Add a to-do', 'aria-label': 'New to-do', autocomplete: 'off' });
        const due = h('input', { type: 'date', 'aria-label': 'Due date' });
        const keep = () => newTodos.set(form, Object.assign({}, newTodos.get(form), { title: title.value, due: due.value }));
        for (const field of [title, due]) { field.addEventListener('input', keep); field.addEventListener('change', keep); }
        title.value = typed.title || '';
        due.value = typed.due || '';
        return h('form', { class: 'add', onsubmit: (event) => {
            event.preventDefault();
            const words = title.value.trim();
            if (!words) return;
            const item = { id: '$new:1', title: words, status: 'open', priority: 'normal' };
            if (due.value) item.due = due.value; else item.no_deadline = true;
            event.target.querySelector('button').disabled = true;
            keep();
            add(item, { title: title.value, due: due.value });
        } }, title, due, more, h('button', { class: 'main', type: 'submit', text: 'Add' }));
    }

    async function todos(id, mine, flash) {
        let state;
        try { state = await ask('binder', { binder: id }); } catch (error) { if (mine === view) show(bar(id, '', '', 0), failure(error)); return; }
        if (mine !== view) return;
        const reload = (line) => todos(id, mine, line);
        const change = changer(id, id, mine, reload);

        const parts = [bar(id, state.name, '', state.cards, state.writable)];
        if (!state.writable) parts.push(h('p', { class: 'note', text: 'This binder cannot be changed from here: ' + (state.state || 'it is read-only') + '.' }));
        if (flash) parts.push(flashLine(flash, mine, reload));
        if (state.writable) parts.push(addForm(id, [], (item, sent) => change('add_item', { item }, 'Added: ' + item.title + '.', sent)));
        for (const bucket of state.buckets || []) {
            parts.push(h('h3', { text: bucket.title + ' · ' + bucket.items.length }));
            parts.push(h('ul', { class: 'list' }, bucket.items.map((item) => todoRow(item, bucket.bucket, state.writable, change))));
        }
        if (!(state.buckets || []).length) parts.push(h('p', { class: 'note', text: 'Nothing is open in this binder.' }));
        if ((state.closed || []).length) {
            parts.push(h('details', {}, h('summary', { text: 'Recently closed · ' + state.closed.length }),
                h('ul', { class: 'list' }, state.closed.map((entry) => h('li', {}, h('div', { class: 'row' },
                    h('div', { text: entry.title }),
                    h('div', { class: 'about', text: [entry.action, entry.closed_on ? dayWords(entry.closed_on) : null].filter(Boolean).join(' · ') })))))));
        }
        show(parts);
    }

    // `where`, on the page of every binder: the binder a to-do is in, as a link to it.
    function todoRow(item, bucket, writable, change, where) {
        const chip = (words, late) => h('span', { class: 'chip' + (late ? ' late' : ''), text: words });
        const chips = [];
        if (item.due) chips.push(chip(bucket === 'today' ? 'today' : dayWords(item.due), bucket === 'overdue'));
        if (item.waiting_on) chips.push(chip('waiting on ' + item.waiting_on));
        if (item.follow_up_at && (bucket === 'waiting' || bucket === 'nudge')) chips.push(chip('follow up ' + dayWords(item.follow_up_at), bucket === 'nudge'));
        if (item.priority === 'high' || item.priority === 'urgent') chips.push(chip(item.priority, true));
        if (item.recurrence) chips.push(chip('repeats'));
        for (const place of Array.isArray(item.contexts) ? item.contexts : []) {
            if (typeof place === 'string' && place !== '@anywhere') chips.push(chip(place));
        }
        if (where) chips.push(h('a', { class: 'chip hue' + where.hue, href: '#/' + where.id, text: where.name }));
        const closing = () => {
            const args = { id: item.id, closed_at: nowUTC(), source: 'user' };
            if (item.recurrence && item.due) args.occurrence_due = item.due;
            return args;
        };
        const more = h('div', { class: 'more', hidden: true },
            item.details ? h('p', { text: item.details }) : null,
            item.notes && typeof item.notes === 'string' ? h('p', { text: item.notes }) : null,
            where && (typeof item.id === 'string' || typeof item.id === 'number') ? h('p', { text: String(item.id) }) : null,
            writable ? h('button', { text: 'Cancel to-do', onclick: (event) => {
                event.target.disabled = true;
                change('drop', closing(), 'Cancelled: ' + item.title + '.');
            } }) : null);
        const row = h('li', {},
            h('div', { class: 'item' },
                writable ? h('button', { class: 'check', 'aria-label': 'Done: ' + item.title, onclick: (event) => {
                    event.currentTarget.disabled = true;
                    change('complete', closing(), 'Done: ' + item.title + '.');
                } }, h('span', {})) : h('span', { class: 'check' }),
                h('div', { class: 'main' },
                    h('button', { class: 'body', 'aria-expanded': 'false', onclick: (event) => {
                        more.hidden = !more.hidden;
                        event.currentTarget.setAttribute('aria-expanded', String(!more.hidden));
                    } }, h('div', { class: 'title', text: item.title || '(no title)' })),
                    chips.length ? h('div', { class: 'chips' }, chips) : null)),
            more);
        return row;
    }

    // ---- What is open in every binder ----

    const groupWords = { overdue: 'overdue', today: 'today', next7: 'this week', waiting: 'waiting' };
    // The binder a new to-do went to last, kept on this device. A browser that keeps nothing still works.
    function lastBinder(set) {
        try {
            if (set !== undefined) localStorage.setItem('sprava.binder', set);
            return localStorage.getItem('sprava.binder') || '';
        } catch (error) { return ''; }
    }

    async function board(mine, flash) {
        let state;
        try { state = await ask('todos'); } catch (error) { if (mine === view) show(home(''), failure(error)); return; }
        if (mine !== view) return;
        const reload = (line) => board(mine, line);
        // A binder keeps its colour whatever the order of the shelf: it comes from the number in its id.
        const names = new Map((state.binders || []).map((binder) => [binder.id, { id: binder.id, name: binder.name, writable: binder.writable === true, hue: Number(String(binder.id).slice(1)) % 6 || 0 }]));
        const groups = state.groups || [];
        const open = groups.reduce((sum, group) => sum + group.items.length, 0);
        if (filter.context && !(state.contexts || []).includes(filter.context)) filter.context = '';

        const counts = [h('span', { class: 'chip', text: open + ' open' })];
        for (const group of groups) {
            if (groupWords[group.group]) counts.push(h('span', { class: 'chip' + (group.group === 'overdue' ? ' late' : ''), text: group.items.length + ' ' + groupWords[group.group] }));
        }

        const list = h('div', {});
        const draw = () => {
            const filtering = Boolean(filter.query.trim() || filter.high || filter.context);
            const parts = [];
            let shown = 0;
            for (const group of groups) {
                const rows = group.items.filter((entry) => entry && entry.item && typeof entry.item === 'object' && names.has(entry.binder)
                    && todoMatches(entry.item, names.get(entry.binder).name, filter));
                if (!rows.length) continue;
                shown += rows.length;
                // A search looks inside every group, shut or not.
                const closed = shut.has(group.group) && !filtering;
                parts.push(h('button', { class: 'group' + (group.group === 'overdue' ? ' late' : ''), 'aria-expanded': String(!closed), onclick: () => {
                    if (shut.has(group.group)) shut.delete(group.group); else shut.add(group.group);
                    draw();
                } }, h('span', { class: 'caret', text: closed ? '▸' : '▾' }), h('span', { text: group.title }),
                    h('span', { class: 'count', text: filtering && rows.length !== group.items.length ? rows.length + ' of ' + group.items.length : String(rows.length) })));
                if (closed) continue;
                parts.push(h('ul', { class: 'list' }, rows.map((entry) => {
                    const where = names.get(entry.binder);
                    return todoRow(entry.item, entry.bucket, where.writable, changer(where.id, '*', mine, reload), where);
                })));
            }
            if (!open) parts.push(h('p', { class: 'note', text: 'Nothing is open. To-dos from every binder show here.' }));
            else if (!shown) parts.push(h('p', { class: 'note', text: 'No to-do matches.' }));
            list.replaceChildren(...parts);
            collapse.textContent = shut.size ? 'Expand all' : 'Collapse all';
        };
        const collapse = h('button', { class: 'pick', type: 'button', onclick: () => {
            if (shut.size) shut.clear(); else for (const group of groups) shut.add(group.group);
            draw();
        } });

        const places = (state.contexts || []).filter((place) => typeof place === 'string');
        const pick = (place, words) => h('button', { class: 'pick', type: 'button', 'aria-pressed': String(filter.context === place), text: words, onclick: (event) => {
            filter.context = place;
            for (const button of event.currentTarget.parentNode.querySelectorAll('button')) button.setAttribute('aria-pressed', 'false');
            event.currentTarget.setAttribute('aria-pressed', 'true');
            draw();
        } });

        const writable = [...names.values()].filter((binder) => binder.writable);
        let form = null;
        if (writable.length) {
            const typed = newTodos.get('*') || {};
            const kept = typed.binder || lastBinder();
            const chosen = writable.find((binder) => binder.id === kept) || writable.find((binder) => binder.id === state.general) || writable[0];
            const option = (value, words, selected) => h('option', { value, selected, text: words });
            const priority = h('select', { 'aria-label': 'Priority' }, ['normal', 'high', 'low'].map((word) => option(word, word, (typed.priority || 'normal') === word)));
            const offered = placeChoices(places, typed.context);
            const place = offered.length ? h('select', { 'aria-label': 'Place' }, option('', 'anywhere', !typed.context), offered.map((word) => option(word, word, typed.context === word))) : null;
            const binder = h('select', { 'aria-label': 'Binder' }, writable.map((one) => {
                const shared = writable.some((other) => other.id !== one.id && fold(other.name) === fold(one.name));
                return option(one.id, shared ? one.name + ' (' + one.id + ')' : one.name, one.id === chosen.id);
            }));
            const keep = () => newTodos.set('*', Object.assign({}, newTodos.get('*'), { priority: priority.value, context: place ? place.value : '', binder: binder.value }));
            for (const field of [priority, place, binder]) { if (field) field.addEventListener('change', keep); }
            form = addForm('*', [priority, place, binder], (item, sent) => {
                item.priority = priority.value;
                if (place && place.value) item.contexts = [place.value];
                lastBinder(binder.value);
                changer(binder.value, '*', mine, reload)('add_item', { item }, 'Added to ' + names.get(binder.value).name + ': ' + item.title + '.', sent);
            });
        }

        const search = h('input', { type: 'text', placeholder: 'Search title, tag, binder or id', 'aria-label': 'Search', autocomplete: 'off',
            oninput: (event) => { filter.query = event.target.value; draw(); } });
        search.value = filter.query;
        const high = h('button', { class: 'pick', type: 'button', 'aria-pressed': String(filter.high), text: 'High only', onclick: (event) => {
            filter.high = !filter.high;
            event.currentTarget.setAttribute('aria-pressed', String(filter.high));
            draw();
        } });
        draw();
        show(home(''),
            h('div', { class: 'counts' }, counts),
            places.length ? h('div', { class: 'picks' }, h('span', { class: 'label', text: 'Where am I' }), pick('', 'Everywhere'), places.map((place) => pick(place, place))) : null,
            form,
            h('div', { class: 'filters' }, search, high, collapse),
            list,
            shelfNotes(state),
            flash ? h('div', { class: 'toast' }, flashLine(flash, mine, reload)) : null);
    }

    // ---- The conversation ----

    // A reply's answer as prose; then its sources, a to-do it suggests and an email it drafted, as the app shows them.
    // A reply in any other shape than the Mac's (`replyData`) is shown as it is.
    function replyParts(turn, id, earlier, say) {
        const data = replyData(turn.reply);
        if (!data) return [prose(turn.reply)];
        const parts = [prose(data.answer)];
        if (data.sources.length) {
            parts.push(h('div', { class: 'quoted' }, h('div', { class: 'label', text: 'Sources' }), data.sources.map((line) => h('p', { text: line }))));
        }
        const task = data.task;
        if (task) {
            const button = h('button', { text: 'Add to To-dos' });
            const done = () => { button.textContent = 'Added to To-dos'; button.disabled = true; };
            if (addedFrom.has(turn.turn_id)) done();
            button.addEventListener('click', async () => {
                button.disabled = true;
                const item = { id: '$new:1', title: task.title, notes: task.details, status: 'open', priority: task.priority, sensitivity: 'private' };
                if (task.due) item.due = task.due; else item.no_deadline = true;
                // Named with the binder the turn was said in, as the app does, so a folder put in its place gets nothing.
                const fields = { binder: id, op: 'add_item', args: { item } };
                if (typeof turn.binder_id === 'string') fields.conversation_binding = turn.binder_id;
                try { await ask('apply', fields); addedFrom.add(turn.turn_id); done(); say(''); }
                catch (error) {
                    // With no answer the to-do may have been added: the button stays shut, as the app's does.
                    if (error instanceof NoAnswer) { button.textContent = 'Not confirmed'; say('The Mac did not answer, so the to-do may or may not have been added. Check To-dos before adding another copy.'); return; }
                    button.disabled = false;
                    say(error instanceof SignedOut ? 'This device is no longer signed in.' : error.message);
                }
            });
            parts.push(h('div', { class: 'quoted' },
                h('div', { class: 'label', text: earlier ? 'Earlier to-do suggestion: check To-dos before adding another copy' : 'Suggested to-do' }),
                h('p', { text: task.title }),
                task.details ? h('p', { text: task.details }) : null,
                h('div', { class: 'label', text: (task.due ? 'Due ' + dayWords(task.due) + ' · ' : '') + task.priority + ' priority' }),
                h('div', { class: 'choices' }, button)));
        }
        const draft = data.draft;
        if (draft) {
            parts.push(h('div', { class: 'quoted' },
                h('div', { class: 'label', text: 'Email draft, not sent. Sprava on the Mac places it in your mail.' }),
                h('p', { text: 'To: ' + draft.to }),
                h('p', { text: 'Subject: ' + draft.subject }),
                h('p', { text: draft.body }),
                draft.grounded ? null : h('div', { class: 'label', text: 'This address is not in the sources this reply used. Check it before sending.' })));
        }
        return parts;
    }

    const whyOff = {
        new: 'Claude is not connected to this binder yet. Connect it in Sprava on the Mac, in the binder’s conversation.',
        disconnected: 'Claude was disconnected from this binder. Connect it again in Sprava on the Mac.',
        moved: 'This binder’s folder moved. Open it in Sprava on the Mac to connect Claude again.',
        unavailable: 'This binder cannot talk now. Open it in Sprava on the Mac to see why.',
    };

    async function talk(id, mine) {
        let state, connection, history;
        try {
            [state, connection] = await Promise.all([ask('binder', { binder: id }), ask('claude_binder', { binder: id })]);
            if (connection.enabled) history = await ask('chat_history', { binder: id });
        } catch (error) { if (mine === view) show(bar(id, '', 'talk', 0), failure(error)); return; }
        if (mine !== view) return;
        if (!connection.enabled) {
            show(bar(id, state.name, 'talk', state.cards, state.writable), h('p', { class: 'note', text: whyOff[connection.reason] || whyOff.unavailable }));
            return;
        }

        const turns = h('div', {});
        const problem = h('p', { class: 'problem', hidden: true });
        const box = h('textarea', { rows: '2', placeholder: 'Write to this binder’s Claude', 'aria-label': 'Message',
            oninput: () => messages.set(id, box.value) });
        box.value = messages.get(id) || '';
        writing = { id, box };
        const send = h('button', { class: 'main', text: 'Send' });
        const stop = h('button', { text: 'Stop', hidden: true });
        let running = null;
        const atBottom = () => window.innerHeight + window.scrollY >= document.body.scrollHeight - 120;
        const toBottom = () => window.scrollTo(0, document.body.scrollHeight);
        const say = (line) => { problem.textContent = line || ''; problem.hidden = !line; };
        const busy = (turn) => {
            running = turn;
            send.disabled = Boolean(turn);
            stop.hidden = !turn;
            stop.disabled = false;
        };

        // `earlier`: a turn that was already over when this page opened, whose suggestion may have been taken.
        function draw(node, turn, earlier) {
            const parts = [h('div', { class: 'said', text: turn.text })];
            if (typeof turn.reply === 'string' && turn.reply) parts.push(...replyParts(turn, id, earlier, say));
            if (turn.phase === 'accepted' || turn.phase === 'running') {
                if (typeof turn.reply_preview === 'string' && turn.reply_preview) {
                    parts.push(h('div', { class: 'status', text: 'Preview · Still working' }),
                        h('pre', { class: 'plain', text: turn.reply_preview }));
                    if (navigator.clipboard?.writeText) {
                        parts.push(h('button', { class: 'quiet', text: 'Copy preview', onclick: async () => {
                            try { await navigator.clipboard.writeText(turn.reply_preview); }
                            catch { say('Select the preview text to copy it.'); }
                        } }));
                    }
                }
                const doing = turn.activity ? turn.activity + (turn.steps > 1 ? ' · step ' + turn.steps : '') : 'Working…';
                parts.push(h('div', { class: 'status', text: doing }));
                if (turn.site_question) parts.push(question(turn));
                if (turn.browser_waiting) {
                    parts.push(h('div', { class: 'status', text: 'Claude asked for Sprava’s built-in browser, which needs the app’s window on the Mac. It goes on without it shortly.' }));
                }
            } else if (turn.phase === 'interrupted') {
                parts.push(h('div', { class: 'status', text: 'Stopped.' }));
            } else if (turn.phase === 'failed') {
                parts.push(h('div', { class: 'status problem', text: 'This turn did not finish' + (turn.reason ? ': ' + turn.reason : '.') }));
            }
            if (turn.changes && turn.changes.summary) {
                const undo = turn.changes.undoable && !turn.changes.undone && settled.includes(turn.phase)
                    ? h('button', { class: 'quiet', text: 'Undo', onclick: async (event) => {
                        event.target.disabled = true;
                        try {
                            const undone = await ask('chat_undo', { binder: id, turn_id: turn.turn_id });
                            const fresh = await ask('chat_poll', { binder: id, request_id: turn.request_id });
                            if (mine !== view) return;
                            draw(node, fresh, earlier);
                            say(undone.undone === true ? '' : 'Not everything in that turn could be undone: something it changed was changed again since. Sprava on the Mac shows what stayed.');
                        } catch (error) { if (mine === view) { say(error.message); event.target.disabled = false; } }
                    } }) : null;
                parts.push(h('div', { class: 'changes' }, h('span', { text: turn.changes.summary + (turn.changes.undone ? ' (undone)' : '') }), undo));
            }
            node.replaceChildren(...parts);
        }

        function question(turn) {
            const answer = (word) => async (event) => {
                for (const button of event.target.parentNode.querySelectorAll('button')) button.disabled = true;
                try { await ask('chat_site_answer', { binder: id, request_id: turn.request_id, question_id: turn.site_question.id, answer: word }); }
                catch (error) { if (mine === view) say(error.message); }
            };
            return h('div', { class: 'question' },
                h('div', { text: (turn.site_question.by_command ? 'A command wants to reach ' : 'Claude wants to reach ') + turn.site_question.host + '.' }),
                h('div', { class: 'choices' },
                    h('button', { class: 'main', text: 'Allow once', onclick: answer('once') }),
                    h('button', { text: 'Always', onclick: answer('always') }),
                    h('button', { text: 'Refuse', onclick: answer('deny') })));
        }

        function add(turn, earlier) {
            const node = h('div', { class: 'turn' });
            draw(node, turn, earlier);
            turns.append(node);
            return node;
        }

        async function follow(node, turn) {
            busy(turn);
            let misses = 0;
            while (mine === view) {
                await new Promise((resolve) => setTimeout(resolve, pollEvery));
                if (mine !== view) return;
                let fresh;
                try { fresh = await ask('chat_poll', { binder: id, request_id: turn.request_id }); misses = 0; }
                catch (error) {
                    if (mine !== view) return;
                    if (error instanceof SignedOut) { show(failure(error)); return; }
                    misses += 1;
                    say(misses > 2 ? error.message : '');
                    continue;
                }
                if (mine !== view) return;
                const stick = atBottom();
                say('');
                // Keep the selection while the person is copying a draft between polls.
                if (!fresh.reply_preview || JSON.stringify(fresh) !== JSON.stringify(running)) draw(node, fresh);
                running = fresh;
                if (stick) toBottom();
                if (settled.includes(fresh.phase)) { busy(null); return; }
            }
        }

        send.addEventListener('click', async () => {
            const typed = box.value, text = typed.trim();
            if (!text || running) return;
            say('');
            send.disabled = true;
            // Nothing is typed while the Mac decides whether it takes the message, so nothing typed is lost with it.
            box.disabled = true;
            const request = newID(), named = [];
            naming.set(id, named);
            let turn;
            try { turn = await ask('chat_send', { binder: id, request_id: request, text }); }
            catch (error) {
                box.disabled = false;
                naming.delete(id);
                mention(id, named);
                if (mine === view) { say(error instanceof SignedOut ? 'This device is no longer signed in.' : error.message); send.disabled = false; }
                return;
            }
            naming.delete(id);
            const left = afterSending(messages.get(id) || '', typed, named);
            if (left) messages.set(id, left); else messages.delete(id);
            if (mine !== view) { if (named.length && writing && writing.id === id) writing.box.value = left; return; }
            box.value = left;
            box.disabled = false;
            const node = add(turn);
            toBottom();
            follow(node, turn);
        });
        stop.addEventListener('click', async () => {
            if (!running) return;
            stop.disabled = true;
            try { await ask('chat_stop', { binder: id, request_id: running.request_id, turn_id: running.turn_id }); }
            catch (error) { if (mine === view) { say(error.message); stop.disabled = false; } }
        });

        show(bar(id, state.name, 'talk', state.cards, state.writable),
            history.more ? h('p', { class: 'note', text: 'Earlier turns are in Sprava on the Mac.' }) : null,
            (history.turns || []).length ? null : h('p', { class: 'note', text: 'Nothing was said here yet.' }),
            turns, problem, h('div', { class: 'composer' }, state.writable === false ? null : picker(id, true, 'Attach', null), box, stop, send));
        let last = null, lastNode = null;
        for (const turn of history.turns || []) { last = turn; lastNode = add(turn, settled.includes(turn.phase)); }
        toBottom();
        // A turn that was running when this page opened goes on being watched.
        if (last && !settled.includes(last.phase)) follow(lastNode, last);
    }

    // ---- The cards that wait ----

    async function cards(id, mine, flash) {
        let state, answer;
        try { [state, answer] = await Promise.all([ask('binder', { binder: id }), ask('proposals', { binder: id })]); }
        catch (error) { if (mine === view) show(bar(id, '', 'cards', 0), failure(error)); return; }
        if (mine !== view) return;
        const list = answer.proposals || [];
        const decide = (command, card, words) => async (event) => {
            for (const button of event.target.parentNode.querySelectorAll('button')) button.disabled = true;
            try {
                await ask(command, { binder: id, proposal: card.id, digest: card.digest });
                if (mine === view) await cards(id, mine, { line: words });
            } catch (error) {
                if (mine === view) await cards(id, mine, { line: error instanceof SignedOut ? 'This device is no longer signed in.' : error.message, problem: true });
            }
        };
        show(bar(id, state.name, 'cards', list.length, state.writable),
            flash ? h('div', { class: 'flash' + (flash.problem ? ' problem' : '') }, h('span', { text: flash.line })) : null,
            list.length ? null : h('p', { class: 'note', text: 'No card is waiting in this binder.' }),
            list.map((card) => {
                const review = card.review || {};
                // A suggestion is sent from the Mac: sending may first make the binder it goes to.
                const yes = review.kind === 'rule' ? ['accept_rule', 'Accept rule', 'Accepted the rule.']
                    : review.kind === 'suggestion' ? null : ['approve', 'Approve', 'Approved.'];
                return h('div', { class: 'card' },
                    h('div', { class: 'title', text: card.title }),
                    (card.lines || []).length ? h('ul', {}, card.lines.map((line) => h('li', { text: line }))) : null,
                    details(review),
                    (card.notes || []).map((note) => h('p', { class: 'notes', text: note })),
                    (review.warnings || []).map((warning) => h('p', { class: 'notes warning', text: warning })),
                    card.verified ? null : h('p', { class: 'notes', text: 'Not written by Sprava, so it can only be rejected.' }),
                    card.verified && !yes ? h('p', { class: 'notes', text: 'Send this one from Sprava on the Mac.' }) : null,
                    h('div', { class: 'choices' },
                        card.verified && yes ? h('button', { class: 'main', text: yes[1], onclick: decide(yes[0], card, yes[2]) }) : null,
                        h('button', { text: 'Reject', onclick: decide('reject', card, 'Rejected.') })));
            }));
    }

    // What a card would add, replace or carry out of the Mac, whole and as text: a rule, the learned rules, a
    // suggestion, an email draft. The button under it acts on exactly this.
    function details(review) {
        const quote = (label, text) => (typeof text === 'string' && text
            ? h('div', { class: 'quoted' }, h('div', { class: 'label', text: label }), h('p', { text })) : null);
        const lines = (label, list) => quote(label, (Array.isArray(list) ? list : []).filter((line) => typeof line === 'string').join('\n'));
        if (review.rule) return [quote('Rule', review.rule.text), quote('Why', review.rule.reason)];
        if (review.rules) return [lines('Learned rules now', review.rules.now), lines('Would become', review.rules.proposed), quote('Why', review.rules.reason)];
        if (review.suggestion) return [quote('Suggestion', review.suggestion.title), quote('Text', review.suggestion.text)];
        if (review.draft) {
            const attached = (review.draft.attachments || []).map((file) => file.name + (file.private ? ' (private)' : ''));
            return [lines('To', review.draft.to), lines('Cc', review.draft.cc), quote('Subject', review.draft.subject),
                quote('Message', review.draft.body), lines('Attached', attached)];
        }
        return [quote('Summary', review.summary)];
    }

    // ---- Briefs, and a binder's documents ----

    function ago(text, today) {
        const then = day(text), now = day(today);
        if (!then || !now) return '';
        const days = Math.round((now - then) / 86400000);
        return days === 0 ? 'today' : days === 1 ? 'yesterday' : days === -1 ? 'tomorrow' : days > 1 ? days + ' days ago' : 'in ' + (-days) + ' days';
    }
    function size(bytes) { return bytes < 1024 ? bytes + ' bytes' : bytes < 1048576 ? Math.max(1, Math.round(bytes / 1024)) + ' KB'
        : bytes < 1073741824 ? Math.round(bytes / 1048576) + ' MB' : (bytes / 1073741824).toFixed(1) + ' GB'; }
    const hue = (id) => Number(String(id).slice(1)) % 6 || 0;

    async function briefs(mine) {
        let state;
        try { state = await ask('briefs'); } catch (error) { if (mine === view) show(home('briefs'), failure(error)); return; }
        if (mine !== view) return;
        const names = new Map((state.binders || []).map((binder) => [binder.id, binder.name]));
        const all = state.briefs || [];
        const list = h('div', {});
        const card = (brief) => h('a', { class: 'card brief', href: '#/' + brief.binder + '/doc/' + brief.ref },
            h('div', { class: 'chips' },
                h('span', { class: 'chip hue' + hue(brief.binder), text: names.get(brief.binder) || '' }),
                brief.kind ? h('span', { class: 'chip', text: brief.kind }) : null,
                brief.day ? h('span', { class: 'chip', text: brief.day + ' · ' + ago(brief.day, state.today) }) : null),
            h('div', { class: 'title', text: brief.title }),
            brief.summary ? h('p', { class: 'notes', text: brief.summary }) : null,
            h('div', { class: 'small', text: size(brief.bytes) + (brief.written ? ' · written ' + brief.written : '') }));
        const draw = (query) => {
            const words = fold(query).split(/\s+/).filter(Boolean);
            const shown = all.filter((brief) => {
                const hay = fold([brief.title, brief.summary, brief.kind, names.get(brief.binder), brief.day].filter(Boolean).join('\n'));
                return words.every((word) => hay.includes(word));
            });
            const current = shown.filter((brief) => brief.current), earlier = shown.filter((brief) => !brief.current);
            list.replaceChildren(
                h('h3', { text: 'Current · ' + current.length }),
                ...(current.length ? current.map(card) : [h('p', { class: 'note', text: all.length ? 'Nothing current.' : 'No briefs yet. Ask a binder’s Claude for one, and it is listed here.' })]),
                ...(earlier.length ? [h('h3', { text: 'Earlier · ' + earlier.length }), ...earlier.map(card)] : []));
        };
        const search = h('input', { type: 'text', placeholder: 'Find a brief', 'aria-label': 'Find a brief', autocomplete: 'off', oninput: (event) => draw(event.target.value) });
        draw('');
        show(home('briefs'), search, list,
            state.more > 0 ? h('p', { class: 'note', text: state.more + ' older briefs are in their binders’ documents.' }) : null,
            shelfNotes(state));
    }

    async function docs(id, mine) {
        let state, answer;
        try { [state, answer] = await Promise.all([ask('binder', { binder: id }), ask('documents', { binder: id })]); }
        catch (error) { if (mine === view) show(bar(id, '', 'docs', 0), failure(error)); return; }
        if (mine !== view) return;
        const all = answer.documents || [];
        const list = h('div', {});
        const row = (one) => {
            const inside = [h('div', { class: 'title', text: one.title }),
                h('div', { class: 'about', text: [one.kind, one.date ? dayWords(one.date) : null, one.path].filter(Boolean).join(' · ') })];
            // What is not text is read on the Mac for now.
            return h('li', {}, one.text ? h('a', { class: 'row doc', href: '#/' + id + '/doc/' + one.ref }, inside) : h('div', { class: 'row doc' }, inside));
        };
        const draw = (query) => {
            const words = fold(query).split(/\s+/).filter(Boolean);
            const shown = all.filter((one) => {
                const hay = fold([one.title, one.kind, one.path, one.date, one.id].filter(Boolean).join('\n'));
                return words.every((word) => hay.includes(word));
            });
            list.replaceChildren(shown.length ? h('ul', { class: 'list' }, shown.map(row))
                : h('p', { class: 'note', text: all.length ? 'No document matches.' : 'This binder has no documents yet.' }));
        };
        const search = h('input', { type: 'text', placeholder: 'Find a document', 'aria-label': 'Find a document', autocomplete: 'off', oninput: (event) => draw(event.target.value) });
        draw('');
        show(bar(id, state.name, 'docs', state.cards, state.writable),
            all.length ? h('div', { class: 'filters' }, search) : null,
            all.some((one) => !one.text) ? h('p', { class: 'note', text: 'Documents that are text open here. The others are read on the Mac.' }) : null,
            list,
            answer.more > 0 ? h('p', { class: 'note', text: answer.more + ' older documents are not listed here.' }) : null);
    }

    async function reader(id, ref, mine) {
        const top = (name) => h('div', { class: 'bar' }, h('div', { class: 'top' }, h('a', { href: '#/' + id + '/docs', text: '‹ Docs' }), h('h2', { text: name || '' })), addingLine(id));
        show(top(''), h('p', { class: 'note', text: 'Loading…' }));
        let one;
        try { one = await ask('document', { binder: id, document: ref }); } catch (error) { if (mine === view) show(top(''), failure(error)); return; }
        if (mine !== view) return;
        const plain = /\.(txt|text)$/i.test(one.path || '');
        show(top(one.name),
            h('h1', { class: 'doc', text: one.title }),
            h('div', { class: 'small', text: [one.kind, one.date ? dayWords(one.date) : null, one.written ? 'written ' + one.written : null].filter(Boolean).join(' · ') }),
            plain ? h('pre', { class: 'plain', text: one.body }) : prose(one.body));
    }

    // ---- Signing in, and which view the address names ----

    // The key the Mac showed once is in the link's fragment, which a browser sends to no server. It is taken out of
    // the address at once, then spent in one POST.
    async function signIn() {
        const match = /^#key=([A-Za-z0-9_-]{8,200})$/.exec(location.hash);
        if (!match) return true;
        history.replaceState(null, '', location.pathname);
        let response;
        try { response = await post('/api/sign-in', { key: match[1] }); } catch (error) { response = null; }
        if (response && response.status === 204) return true;
        show(h('h1', { text: 'Sprava' }), signInForm(response ? 'This link no longer works. A link signs in one device, once, within ten minutes.' : 'The Mac did not answer.'));
        return false;
    }

    function route() {
        view += 1;
        const mine = view;
        window.scrollTo(0, 0);
        const match = /^#\/(b[1-9][0-9]{0,8})(?:\/(talk|cards|docs|doc\/([0-9a-f]{16})))?$/.exec(location.hash);
        // The page of every binder's to-dos has room for a to-do's chips beside its title on a wide screen.
        app.classList.toggle('wide', !match && location.hash !== '#/device' && location.hash !== '#/binders' && location.hash !== '#/briefs');
        if (location.hash === '#/device') { anotherDevice(mine); return; }
        if (location.hash === '#/binders') { binders(mine); return; }
        if (location.hash === '#/briefs') { show(home('briefs'), h('p', { class: 'note', text: 'Loading…' })); briefs(mine); return; }
        if (match && match[3]) { reader(match[1], match[3], mine); return; }
        if (!match) { show(home(''), h('p', { class: 'note', text: 'Loading…' })); board(mine); return; }
        show(bar(match[1], '', match[2] || '', 0), h('p', { class: 'note', text: 'Loading…' }));
        if (match[2] === 'talk') talk(match[1], mine);
        else if (match[2] === 'cards') cards(match[1], mine);
        else if (match[2] === 'docs') docs(match[1], mine);
        else todos(match[1], mine);
    }

    window.addEventListener('hashchange', route);
    signIn().then((signedIn) => { if (signedIn) route(); });
})();
