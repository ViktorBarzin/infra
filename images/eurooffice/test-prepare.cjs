// Exercise the release API before it goes in the image. Only the DOM and
// the second window are fakes. The connector fetches api.js again on click.
const assert = require('node:assert/strict')
const { readFileSync } = require('node:fs')
const { runInNewContext } = require('node:vm')
const { test } = require('node:test')
const source = readFileSync(process.argv[2], 'utf8')

for (const mode of ['edit', 'view', 'wrong-format', 'early', 'foreign', 'closed']) {
    test(mode, async () => {
        const sent = []
        let opened
        const listeners = new Set()
        const window = {
            location: { origin: 'https://files.test', search: '' }, JSON,
            addEventListener(type, fn) { if (type === 'message') listeners.add(fn) },
            removeEventListener(type, fn) { listeners.delete(fn) },
        }
        let current
        const parentNode = { replaceChild(node) { current = node } }
        const slot = { id: 'slot', parentNode, before(node) { current = node }, remove() {} }
        const document = {
            getElementById: () => slot,
            getElementsByTagName: () => [{src: 'https://office.test/web-apps/apps/api/documents/api.js'}],
            createElement: () => ({
                setAttribute() {}, isConnected: true, parentNode,
                remove() { if (current === this) current = null },
                contentWindow: { postMessage(data, origin) {
                    const message = JSON.parse(data)
                    if (message.command === 'openDocument') opened = message.data.doc
                    sent.push([message.command, origin])
                } },
            }),
        }
        const context = { window, document, URL, queueMicrotask }
        runInNewContext(source, context)
        const prepared = window.DocsAPI.DocEditor.prepare(slot, 'docx', {lang: 'en'})
        const frame = current
        if (mode !== 'early') {
            for (const receive of listeners) receive({
                source: mode === 'foreign' ? window : frame.contentWindow,
                origin: 'https://office.test',
                data: JSON.stringify({frameEditorId: 'slot', event: 'onAppReady'}),
            })
        }
        assert.deepEqual(sent, [])
        if (mode === 'closed') {
            prepared.cancel()
            assert.equal(current, null)
        } else {
            runInNewContext(source, context)
            const options = Object.freeze({action: 'bookmark'})
            const editor = new window.DocsAPI.DocEditor('slot', {
                document: {fileType: mode === 'wrong-format' ? 'xlsx' : 'docx', options, key: 'key', url: 'https://files.test/file'},
                editorConfig: {mode: mode === 'view' ? 'view' : 'edit'},
            }, prepared)
            assert.equal(current === frame, mode === 'edit')
            await Promise.resolve()
            assert.deepEqual(sent, mode === 'edit' ? [['init','https://office.test'],['openDocument','https://office.test']] : [])
            if (mode === 'edit') {
                assert.deepEqual(opened.options, {action: 'bookmark', preloadDefaultFonts: true})
                assert.deepEqual(options, {action: 'bookmark'})
            } else {
                for (const receive of listeners) receive({
                    source: current.contentWindow, origin: 'https://office.test',
                    data: JSON.stringify({frameEditorId: 'slot', event: 'onAppReady'}),
                })
                assert.deepEqual(opened.options, {action: 'bookmark'})
            }
            editor.destroyEditor()
        }
        assert.equal(listeners.size, 0)
    })
}
