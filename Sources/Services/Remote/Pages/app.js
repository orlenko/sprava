// The remote pages (docs/remote.md sections 3 and 4): the binders, a binder's to-dos, its conversation with Claude
// and the cards that wait. Everything goes to the Mac as a JSON POST from this page, by `fetch`: with the door's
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
    // The turns whose suggested to-do was added from this page, so its button is not offered twice.
    const addedFrom = new Set();

    class SignedOut extends Error {}
    // The request may or may not have reached the Mac.
    class NoAnswer extends Error {}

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
            throw new NoAnswer('The Mac did not answer. Check that it is awake and that Tailscale is on here.');
        }
        if (response.status === 403) throw new SignedOut();
        if (!response.ok) throw new Error('The Mac refused this request (' + response.status + ').');
        const answer = await response.json();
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

    async function binders(mine) {
        show(h('h1', { text: 'Sprava' }), h('p', { class: 'note', text: 'Loading…' }));
        let answer;
        try { answer = await ask('binders'); } catch (error) { if (mine === view) show(h('h1', { text: 'Sprava' }), failure(error)); return; }
        if (mine !== view) return;
        const rows = (answer.binders || []).map((binder) => {
            const counts = binder.counts || {};
            const chips = Object.keys(countWords).filter((key) => counts[key] > 0)
                .map((key) => h('span', { class: 'chip' + (key === 'overdue' ? ' late' : ''), text: counts[key] + ' ' + countWords[key] }));
            if (binder.cards > 0) chips.push(h('span', { class: 'chip cards', text: binder.cards + (binder.cards === 1 ? ' card' : ' cards') }));
            if (binder.archived) chips.push(h('span', { class: 'chip', text: 'archived' }));
            return h('li', {}, h('a', { class: 'row', href: '#/' + binder.id },
                h('div', { class: 'name', text: binder.name }),
                binder.description ? h('div', { class: 'about', text: binder.description }) : null,
                chips.length ? h('div', { class: 'chips' }, chips) : null));
        });
        show(h('h1', { text: 'Sprava' }),
            rows.length ? h('ul', { class: 'list' }, rows) : h('p', { class: 'note', text: 'No binders are on the shelf yet.' }),
            answer.unlisted > 0 ? h('p', { class: 'note', text: answer.unlisted === 1
                ? 'One binder was just added on the Mac and will be listed within a few minutes.'
                : answer.unlisted + ' binders were just added on the Mac and will be listed within a few minutes.' }) : null,
            answer.note ? h('p', { class: 'problem', text: answer.note }) : null,
            h('p', { class: 'foot' }, h('a', { href: '#/device', text: 'Sign in another device' })));
    }

    // ---- A code for one more device ----

    function anotherDevice(mine) {
        const name = h('input', { type: 'text', placeholder: 'Its name, such as Work laptop', 'aria-label': 'Device name', autocomplete: 'off', maxlength: '64' });
        const button = h('button', { class: 'main', type: 'submit', text: 'Make a Code' });
        const out = h('div', {});
        show(h('div', { class: 'bar' }, h('div', { class: 'top' }, h('a', { href: '#/', text: '‹ Binders' }), h('h2', { text: 'Another device' }))),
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

    function bar(id, name, tab, cards) {
        const link = (key, words) => h('a', { href: '#/' + id + (key ? '/' + key : ''), class: tab === key ? 'here' : null, text: words });
        return h('div', { class: 'bar' },
            h('div', { class: 'top' }, h('a', { href: '#/', text: '‹ Binders' }), h('h2', { text: name || '' })),
            h('div', { class: 'tabs' }, link('', 'To-dos'), link('talk', 'Talk'), link('cards', cards > 0 ? 'Cards (' + cards + ')' : 'Cards')));
    }

    // ---- To-dos ----

    async function todos(id, mine, flash) {
        let state;
        try { state = await ask('binder', { binder: id }); } catch (error) { if (mine === view) show(bar(id, '', '', 0), failure(error)); return; }
        if (mine !== view) return;
        const reload = (line) => todos(id, mine, line);
        const change = async (op, args, words, sent) => {
            try {
                const done = await ask('apply', { binder: id, op, args });
                // Only the to-do that was added leaves the form; words typed since stay.
                const typed = newTodos.get(id);
                if (sent && typed && typed.title === sent.title && typed.due === sent.due) newTodos.delete(id);
                if (mine !== view) return;
                const line = done.next_due ? words + ' Next: ' + dayWords(done.next_due) + '.' : words;
                await reload(done.op ? { line, op: done.op } : { line });
            } catch (error) {
                if (mine === view) await reload({ line: error instanceof SignedOut ? 'This device is no longer signed in.' : error.message, problem: true });
            }
        };

        const parts = [bar(id, state.name, '', state.cards)];
        if (!state.writable) parts.push(h('p', { class: 'note', text: 'This binder cannot be changed from here: ' + (state.state || 'it is read-only') + '.' }));
        if (flash) {
            parts.push(h('div', { class: 'flash' + (flash.problem ? ' problem' : '') }, h('span', { text: flash.line }),
                flash.op ? h('button', { class: 'quiet', text: 'Undo', onclick: async (event) => {
                    event.target.disabled = true;
                    try { await ask('undo', { binder: id, op_id: flash.op }); if (mine === view) await reload({ line: 'Undone.' }); }
                    catch (error) { if (mine === view) await reload({ line: error.message, problem: true }); }
                } }) : null));
        }
        if (state.writable) {
            const typed = newTodos.get(id) || { title: '', due: '' };
            const keep = () => newTodos.set(id, { title: title.value, due: due.value });
            const title = h('input', { type: 'text', placeholder: 'Add a to-do', 'aria-label': 'New to-do', autocomplete: 'off', oninput: keep });
            const due = h('input', { type: 'date', 'aria-label': 'Due date', oninput: keep, onchange: keep });
            title.value = typed.title;
            due.value = typed.due;
            parts.push(h('form', { class: 'add', onsubmit: (event) => {
                event.preventDefault();
                const words = title.value.trim();
                if (!words) return;
                const item = { id: '$new:1', title: words, status: 'open', priority: 'normal' };
                if (due.value) item.due = due.value; else item.no_deadline = true;
                event.target.querySelector('button').disabled = true;
                keep();
                change('add_item', { item }, 'Added: ' + words + '.', { title: title.value, due: due.value });
            } }, title, due, h('button', { class: 'main', type: 'submit', text: 'Add' })));
        }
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

    function todoRow(item, bucket, writable, change) {
        const meta = [];
        if (item.due) meta.push(dayWords(item.due));
        if (item.waiting_on) meta.push('waiting on ' + item.waiting_on);
        if (item.follow_up_at && (bucket === 'waiting' || bucket === 'nudge')) meta.push('follow up ' + dayWords(item.follow_up_at));
        if (item.priority === 'high' || item.priority === 'urgent') meta.push(item.priority);
        if (item.recurrence) meta.push('repeats');
        const closing = () => {
            const args = { id: item.id, closed_at: nowUTC(), source: 'user' };
            if (item.recurrence && item.due) args.occurrence_due = item.due;
            return args;
        };
        const more = h('div', { class: 'more', hidden: true },
            item.details ? h('p', { text: item.details }) : null,
            item.notes && typeof item.notes === 'string' ? h('p', { text: item.notes }) : null,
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
                h('button', { class: 'body', 'aria-expanded': 'false', onclick: (event) => {
                    more.hidden = !more.hidden;
                    event.currentTarget.setAttribute('aria-expanded', String(!more.hidden));
                } },
                    h('div', { class: 'title', text: item.title || '(no title)' }),
                    meta.length ? h('div', { class: 'meta' + (bucket === 'overdue' ? ' late' : ''), text: meta.join(' · ') }) : null)),
            more);
        return row;
    }

    // ---- The conversation ----

    // A reply's text as paragraphs, headings, lists and code. Text only: nothing in it becomes markup.
    function prose(text) {
        const out = h('div', { class: 'reply' });
        const lines = String(text || '').split('\n');
        let list = null, paragraph = [];
        const flush = () => { if (paragraph.length) { out.append(h('p', {}, inline(paragraph.join('\n')))); paragraph = []; } };
        for (let i = 0; i < lines.length; i += 1) {
            const line = lines[i];
            if (line.startsWith('```')) {
                flush(); list = null;
                const code = [];
                for (i += 1; i < lines.length && !lines[i].startsWith('```'); i += 1) code.push(lines[i]);
                out.append(h('pre', { text: code.join('\n') }));
                continue;
            }
            const heading = /^#{1,6}\s+(.*)$/.exec(line);
            const bullet = /^\s*[-*]\s+(.*)$/.exec(line);
            const numbered = /^\s*\d+[.)]\s+(.*)$/.exec(line);
            if (heading) { flush(); list = null; out.append(h('h4', {}, inline(heading[1]))); continue; }
            if (bullet || numbered) {
                flush();
                const tag = bullet ? 'UL' : 'OL';
                if (!list || list.tagName !== tag) { list = h(tag.toLowerCase(), {}); out.append(list); }
                list.append(h('li', {}, inline((bullet || numbered)[1])));
                continue;
            }
            list = null;
            if (line.trim() === '') flush(); else paragraph.push(line);
        }
        flush();
        return out;
    }

    function inline(text) {
        const nodes = [];
        const pattern = /`([^`\n]{1,2000})`|\*\*([^*\n]{1,2000})\*\*|\[([^\]\n]{1,300})\]\((https?:\/\/[^\s)]{1,2000})\)|(https?:\/\/[^\s<>)]+)/g;
        let last = 0, match;
        while ((match = pattern.exec(text)) !== null) {
            if (match.index > last) nodes.push(text.slice(last, match.index));
            if (match[1] !== undefined) nodes.push(h('code', { text: match[1] }));
            else if (match[2] !== undefined) nodes.push(h('strong', { text: match[2] }));
            else nodes.push(h('a', { href: match[4] || match[5], rel: 'noreferrer noopener', target: '_blank', text: match[3] || match[5] }));
            last = pattern.lastIndex;
        }
        if (last < text.length) nodes.push(text.slice(last));
        return nodes;
    }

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
            show(bar(id, state.name, 'talk', state.cards), h('p', { class: 'note', text: whyOff[connection.reason] || whyOff.unavailable }));
            return;
        }

        const turns = h('div', {});
        const problem = h('p', { class: 'problem', hidden: true });
        const box = h('textarea', { rows: '2', placeholder: 'Write to this binder’s Claude', 'aria-label': 'Message',
            oninput: () => messages.set(id, box.value) });
        box.value = messages.get(id) || '';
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
                draw(node, fresh);
                running = fresh;
                if (stick) toBottom();
                if (settled.includes(fresh.phase)) { busy(null); return; }
            }
        }

        send.addEventListener('click', async () => {
            const text = box.value.trim();
            if (!text || running) return;
            say('');
            send.disabled = true;
            // Nothing is typed while the Mac decides whether it takes the message, so nothing typed is lost with it.
            box.disabled = true;
            const request = newID();
            let turn;
            try { turn = await ask('chat_send', { binder: id, request_id: request, text }); }
            catch (error) {
                box.disabled = false;
                if (mine === view) { say(error instanceof SignedOut ? 'This device is no longer signed in.' : error.message); send.disabled = false; }
                return;
            }
            if (messages.get(id) === box.value) messages.delete(id);
            if (mine !== view) return;
            box.value = '';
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

        show(bar(id, state.name, 'talk', state.cards),
            history.more ? h('p', { class: 'note', text: 'Earlier turns are in Sprava on the Mac.' }) : null,
            (history.turns || []).length ? null : h('p', { class: 'note', text: 'Nothing was said here yet.' }),
            turns, problem, h('div', { class: 'composer' }, box, stop, send));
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
        show(bar(id, state.name, 'cards', list.length),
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
        if (location.hash === '#/device') { anotherDevice(mine); return; }
        const match = /^#\/(b[1-9][0-9]{0,8})(?:\/(talk|cards))?$/.exec(location.hash);
        if (!match) { binders(mine); return; }
        show(bar(match[1], '', match[2] || '', 0), h('p', { class: 'note', text: 'Loading…' }));
        if (match[2] === 'talk') talk(match[1], mine);
        else if (match[2] === 'cards') cards(match[1], mine);
        else todos(match[1], mine);
    }

    window.addEventListener('hashchange', route);
    signIn().then((signedIn) => { if (signedIn) route(); });
})();
