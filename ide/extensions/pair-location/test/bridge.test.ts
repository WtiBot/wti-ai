import test = require('node:test');
import assert = require('node:assert/strict');
import fs = require('node:fs');
import os = require('node:os');
import path = require('node:path');
import Module = require('node:module');

class Position {
    constructor(readonly line: number, readonly character: number) {}
    isEqual(other: Position) { return this.line === other.line && this.character === other.character; }
}
class Selection {
    constructor(readonly anchor: Position, readonly active: Position) {}
}
function fileUri(file: string) { return { scheme: 'file', fsPath: file }; }

test('starts only on command, updates within a second, reveals range, refuses escape, and stops', async () => {
    const parent = fs.mkdtempSync(path.join(os.tmpdir(), 'wti-pair-test-'));
    const root = path.join(parent, 'workspace'), dir = path.join(parent, 'state');
    fs.mkdirSync(root); fs.mkdirSync(dir, { mode: 0o700 });
    const oldRoot = process.env.WTI_PAIR_ROOT, oldDir = process.env.WTI_PAIR_DIR;
    const auto = process.env.WTI_PAIR_AUTOSTART === "1";
    process.env.WTI_PAIR_ROOT = root; process.env.WTI_PAIR_DIR = dir;
    const a = path.join(root, 'Alpha.java'), b = path.join(root, 'Beta.java');
    const text = 'one\ntwo\nthree\n';
    fs.writeFileSync(a, text); fs.writeFileSync(b, text);
    fs.symlinkSync('/etc/hosts', path.join(root, 'escape'));
    const docs = (file: string) => ({ uri: fileUri(file), isDirty: false, version: 1,
        validatePosition(p: Position) { return p.line <= 3 && p.character <= 3 ? p : new Position(0, 0); } });
    const win = {
        activeTextEditor: { document: docs(a), selection: new Selection(new Position(0, 2), new Position(1, 1)),
            revealRange(_range: Selection) {} },
        createStatusBarItem: () => ({ show() {}, hide() {} }),
        showWarningMessage: (message: string) => assert.fail(message),
        async showTextDocument(document: ReturnType<typeof docs>, opts: { selection: Selection }) {
            this.activeTextEditor = { document, selection: opts.selection, revealRange() {} };
            return this.activeTextEditor;
        },
    };
    const commands = new Map<string, () => void>();
    const api = { Position, Selection, Uri: {file: fileUri}, window: win, StatusBarAlignment: { Left: 1 },
        TextEditorRevealType: { InCenterIfOutsideViewport: 1 },
        workspace: { workspaceFolders: [{ uri: fileUri(root) }],
            async openTextDocument(uri: ReturnType<typeof fileUri>) { return docs(uri.fsPath); } },
        commands: { registerCommand(name: string, handler: () => void) { commands.set(name, handler); return { dispose() {} }; } } };
    const loader = Module as unknown as { _load: (...args: unknown[]) => unknown };
    const saved = loader._load;
    loader._load = (id, ...rest) => id === 'vscode' ? api : saved(id, ...rest);
    const bridge = require(process.env.WTI_PAIR_TEST_ENTRY ?? '../dist/extension.js');
    loader._load = saved;
    const file = path.join(dir, 'current.json');
    function read() { return JSON.parse(fs.readFileSync(file, 'utf8')); }
    async function latest(predicate: (value: ReturnType<typeof read>) => boolean) {
        const limit = Date.now() + 3000;
        while (Date.now() < limit) {
            if (fs.existsSync(file)) {
                const value = read();
                if (predicate(value)) return value;
            }
            await new Promise(resolve => setTimeout(resolve, 30));
        }
        assert.fail('Timed out waiting for heartbeat');
    }
    try {
        bridge.activate({ subscriptions: [] });
        assert.equal(fs.existsSync(file), false);
        assert.equal(fs.existsSync(path.join(dir, 'owner')), auto);
        if (!auto) commands.get('wti.pair.start')?.();
        const first = await latest(v => v.editor?.file === 'Alpha.java');
        assert.deepEqual(first.editor.cursor, { line: 2, column: 2 });
        assert.deepEqual(first.editor.selection.anchor, { line: 1, column: 3 });
        assert.equal(JSON.stringify(first).includes('three'), false);
        assert.equal(fs.statSync(file).mode & 0o777, 0o600);
        const request = (id: string, file: string, session = first.session) => fs.writeFileSync(
            path.join(dir, 'reveal.json'), JSON.stringify({ version: 1, session, id, file,
                expiresAt: Date.now() + 10000, anchor: { line: 2, column: 1 }, active: { line: 2, column: 4 } }),
            { mode: 0o600 });
        request('reveal-1', 'Beta.java');
        const shown = await latest(v => v.reveal?.id === 'reveal-1');
        assert.equal(shown.reveal.result, 'shown');
        assert.equal(shown.editor.file, 'Beta.java');
        assert.deepEqual(shown.editor.selection.active, { line: 2, column: 4 });
        assert.equal(fs.readFileSync(b, 'utf8'), text);
        request('escape', 'escape');
        const refused = await latest(v => v.reveal?.id === 'escape');
        assert.equal(refused.reveal.result, 'refused');
        assert.equal(refused.editor.file, 'Beta.java');
        request('other-session', 'Alpha.java', 'old-session');
        const next = await latest(v => v.capturedAt > refused.capturedAt);
        assert.equal(next.reveal.id, 'escape');
        assert.equal(next.editor.file, 'Beta.java');
        commands.get('wti.pair.stop')?.();
        assert.equal(fs.existsSync(file), false);
        assert.equal(fs.existsSync(path.join(dir, 'owner')), false);
    } finally {
        bridge.deactivate();
        if (oldRoot === undefined) delete process.env.WTI_PAIR_ROOT;
        else process.env.WTI_PAIR_ROOT = oldRoot;
        if (oldDir === undefined) delete process.env.WTI_PAIR_DIR;
        else process.env.WTI_PAIR_DIR = oldDir;
        fs.rmSync(parent, { recursive: true, force: true });
    }
});
