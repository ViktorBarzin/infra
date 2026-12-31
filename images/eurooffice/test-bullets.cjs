const { readFileSync } = require('node:fs')
const { runInNewContext } = require('node:vm')
const assert = require('node:assert/strict')
const { test } = require('node:test')
// Exercise both binary numbering paths from the pinned SDK. The fake stream
// delivers a level's text before its font, just as a Word file can.
const src = readFileSync('word/Editor/Serialize2.js', 'utf8')
const level = readFileSync('word/Editor/Numbering/NumberingLvl.js', 'utf8')
const reader = src.slice(
    src.indexOf('function Binary_NumberingTableReader('),
    src.indexOf('function Binary_HdrFtrTableReader('),
)
for (const [kind, font, value, expected] of [
    ['mapped bullet', 'Symbol', '\uf0b7', []],
    ['unmapped symbol', 'Symbol', '\uf0b9', ['\uf0b9']],
    ['different face', 'Arial', '\uf0b7', ['\uf0b7']],
    ['Korean list', 'Arial', '가', ['가']],
]) {
    test(kind, () => {
        const seen = []
        const ctx = {
            window: {},
            AscCommon: {},
            Asc: { c_oAscNumberingFormat: { Bullet: 1 }, c_oAscNumberingSuff: {} },
            AscWord: { GetNumberingSymbolsByFormat: () => '' },
            CTextPr: function () {
                this.RFonts = {}
            },
            CParaPr: function () {},
            c_oSerConstants: { ReadOk: 0 },
            c_oSerNumTypes: {
                Lvl: 1,
                lvl_LvlText: 2,
                lvl_LvlTextItem: 3,
                lvl_LvlTextItemText: 4,
                lvl_TextPr: 5,
            },
            Binary_CommonReader: function () {
                this.Read2 = (_, read) => {
                    read(2, 3)
                    read(5, 1)
                }
                this.Read1 = (len, read) => read(len, len + 1)
            },
            Binary_rPrReader: function () {
                this.Read = (_, pr) => {
                    pr.RFonts = { Ascii: { Name: font }, HAnsi: { Name: font } }
                }
            },
            Binary_pPrReader: function () {},
            numbering_lvltext_Text: 1,
            AscFonts: {
                IsCheckSymbols: true,
                FontPickerByCharacter: {
                    checkTextLight() {},
                    getFontsByString(v) {
                        if (v) seen.push(v)
                    },
                },
            },
            g_fontApplication: {
                GetFontInfoName(name, dest) {
                    if (name === 'Symbol') dest.Replace = { IsSymbolSrc: true, Name: 'OpenSymbol' }
                },
                GetReplaceGlyph(c, map) {
                    return map.Name === 'OpenSymbol' && c === 0xf0b7 ? 0xe12c : c
                },
            },
        }
        runInNewContext(level + '\n' + reader, ctx)
        const r = new ctx.Binary_NumberingTableReader({}, {}, { GetString2LE: () => value })
        let result
        r.ReadLevels(1, 1, 0, {
            Lvl: [null],
            SetLvl(_, item) {
                result = item
            },
        })
        assert.equal(result.LvlText[0].GetValue(), value)
        assert.deepEqual(seen, expected)
        seen.length = 0
        const override = {}
        r.ReadLvlOverride(1, 1, override)
        assert.equal(override.Lvl.LvlText[0].GetValue(), value)
        assert.deepEqual(seen, expected)
    })
}
