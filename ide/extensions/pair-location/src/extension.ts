import vscode = require('vscode');
import fs = require('node:fs');
import path = require('node:path');
const { randomUUID } = require('node:crypto') as typeof import('node:crypto');

type Point = { line: number; column: number }; // 1-based, UTF-16 columns.
type Reveal = { version: 1; session: string; id: string; expiresAt: number;
    file: string; anchor: Point; active: Point };
type Pair = { dir: string; root: string; session: string; seen: Set<string>;
    status?: { id: string; result: 'shown' | 'refused' } };

let pair: Pair | undefined;
let timer: ReturnType<typeof setInterval> | undefined;
let busy = false;
let badge: vscode.StatusBarItem;

function privateDir(dir: string): boolean {
    const info = fs.lstatSync(dir);
    return info.isDirectory() && (info.mode & 0o077) === 0 && info.uid === process.getuid?.();
}

function publish(p: Pair, value: unknown): void {
    const tmp = path.join(p.dir, 'current.' + p.session + '.tmp');
    const final = path.join(p.dir, 'current.json');
    fs.writeFileSync(tmp, JSON.stringify(value) + '\n', { flag: 'wx', mode: 0o600 });
    try { fs.renameSync(tmp, final); }
    finally { try { fs.unlinkSync(tmp); } catch { /* renamed */ } }
}

function safeRelative(file: string): boolean {
    return file.length > 0 && file.length < 1024 &&
        file.split('/').every(part => part.length > 0 && !part.startsWith('.') && !/[\\\x00-\x1f]/.test(part));
}

function fileAt(p: Pair, file: string): string {
    if (!safeRelative(file)) throw new Error('Outside shared files');
    const candidate = path.join(p.root, file);
    const resolved = fs.realpathSync(candidate);
    if (resolved !== candidate || !resolved.startsWith(p.root + path.sep) ||
        !fs.statSync(resolved).isFile()) throw new Error('Outside shared files');
    return resolved;
}

function toPoint(p: vscode.Position): Point { return { line: p.line + 1, column: p.character + 1 }; }

function fromPoint(p: Point): vscode.Position {
    if (!p || !Number.isSafeInteger(p.line) || !Number.isSafeInteger(p.column) ||
        p.line < 1 || p.column < 1 || p.line > 1000000 || p.column > 1000000) {
        throw new Error('Invalid editor position');
    }
    return new vscode.Position(p.line - 1, p.column - 1);
}

function sample(p: Pair): object | null {
    const e = vscode.window.activeTextEditor;
    if (!e || e.document.uri.scheme !== 'file') return null;
    const local = path.relative(p.root, e.document.uri.fsPath);
    try { fileAt(p, local); } catch { return null; }
    return { file: local, cursor: toPoint(e.selection.active),
        selection: { anchor: toPoint(e.selection.anchor), active: toPoint(e.selection.active) },
        dirty: e.document.isDirty, documentVersion: e.document.version };
}

function readReveal(p: Pair): Reveal | undefined {
    const fd = fs.openSync(path.join(p.dir, 'reveal.json'), fs.constants.O_RDONLY | fs.constants.O_NOFOLLOW);
    try {
        const info = fs.fstatSync(fd);
        if (!info.isFile() || info.uid !== process.getuid?.() || (info.mode & 0o077) !== 0 ||
            info.size > 4096) return;
        const buffer = Buffer.alloc(info.size);
        if (fs.readSync(fd, buffer, 0, info.size, 0) !== info.size) return;
        const value: Reveal = JSON.parse(buffer.toString('utf8'));
        if (value.version !== 1 || value.session !== p.session ||
            typeof value.id !== 'string' || !/^[a-zA-Z0-9_-]{1,80}$/.test(value.id) ||
            !Number.isSafeInteger(value.expiresAt) ||
            value.expiresAt < Date.now() || value.expiresAt > Date.now() + 15000 ||
            typeof value.file !== 'string' || p.seen.has(value.id) || p.seen.size >= 4096) return;
        return value;
    } finally { fs.closeSync(fd); }
}

async function reveal(p: Pair): Promise<void> {
    let request: Reveal | undefined;
    try { request = readReveal(p); } catch { return; }
    if (!request) return;
    p.seen.add(request.id);
    try {
        const target = fileAt(p, request.file);
        const a = fromPoint(request.anchor), b = fromPoint(request.active);
        const doc = await vscode.workspace.openTextDocument(vscode.Uri.file(target));
        if (pair !== p || !doc.validatePosition(a).isEqual(a) || !doc.validatePosition(b).isEqual(b)) {
            throw new Error('Invalid editor position');
        }
        const selection = new vscode.Selection(a, b);
        const editor = await vscode.window.showTextDocument(doc, { selection, preview: true });
        if (pair !== p) return;
        editor.selection = selection;
        editor.revealRange(selection, vscode.TextEditorRevealType.InCenterIfOutsideViewport);
        p.status = { id: request.id, result: 'shown' };
    } catch { p.status = { id: request.id, result: 'refused' }; }
}

async function tick(): Promise<void> {
    const p = pair;
    if (!p || busy) return;
    busy = true;
    try {
        await reveal(p);
        if (pair === p) publish(p, { version: 1, session: p.session, capturedAt: Date.now(),
            editor: sample(p), reveal: p.status });
    } catch {
        stop();
        void vscode.window.showWarningMessage('WTI Pair stopped: the local exchange is unavailable.');
    } finally { busy = false; }
}

function stop(): void {
    const p = pair;
    pair = undefined;
    if (timer) clearInterval(timer);
    timer = undefined;
    badge?.hide();
    if (!p) return;
    for (const name of ['current.json', 'owner', 'current.' + p.session + '.tmp']) {
        try { fs.unlinkSync(path.join(p.dir, name)); } catch { /* no active record */ }
    }
}

function start(): void {
    if (pair || busy) return;
    const dir = process.env.WTI_PAIR_DIR, root = process.env.WTI_PAIR_ROOT;
    try {
        if (!dir || !root || !path.isAbsolute(dir) || !path.isAbsolute(root) ||
            fs.realpathSync(dir) !== dir || fs.realpathSync(root) !== root || !privateDir(dir) ||
            !vscode.workspace.workspaceFolders?.some(folder => folder.uri.scheme === 'file' &&
                folder.uri.fsPath === root)) throw new Error('Pairing workspace not configured');
        const session = randomUUID();
        fs.writeFileSync(path.join(dir, 'owner'), session, { flag: 'wx', mode: 0o600 });
        pair = { dir, root, session, seen: new Set() };
        badge.show();
        timer = setInterval(() => { void tick(); }, 1000);
        void tick();
    } catch {
        void vscode.window.showWarningMessage('WTI Pair could not start. Check the private exchange and workspace, or stop the other pairing tab.');
    }
}

function activate(context: vscode.ExtensionContext): void {
    badge = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Left);
    badge.text = '$(broadcast) Pairing on';
    badge.tooltip = 'Stop sharing the active file and selection with Sys';
    badge.command = 'wti.pair.stop';
    context.subscriptions.push(badge, vscode.commands.registerCommand('wti.pair.start', start),
        vscode.commands.registerCommand('wti.pair.stop', stop), { dispose: stop });
    if (process.env.WTI_PAIR_AUTOSTART === "1") start();
}

function deactivate(): void { stop(); }

module.exports = { activate, deactivate };
