const {mathjax} = require('mathjax-full/js/mathjax.js')
const {TeX} = require('mathjax-full/js/input/tex.js')
const {SVG} = require('mathjax-full/js/output/svg.js')
const {liteAdaptor} = require('mathjax-full/js/adaptors/liteAdaptor.js')
const {RegisterHTMLHandler} = require('mathjax-full/js/handlers/html.js')
require('mathjax-full/js/input/tex/ams/AmsConfiguration.js')
require('mathjax-full/js/input/tex/boldsymbol/BoldsymbolConfiguration.js')
const adaptor = liteAdaptor()
RegisterHTMLHandler(adaptor)

function fail(_document, _math, error) { throw error }
const input = new TeX({
  packages: ['base', 'ams', 'boldsymbol'],
  maxMacros: 500, maxBuffer: 10240,
  formatError: (_jax, error) => { throw error }
})
const output = new SVG({fontCache: 'none', internalSpeechTitles: false})
const doc = mathjax.document('', {InputJax: input, OutputJax: output, compileError: fail, typesetError: fail})

// Serialize only vector geometry. No text fallback, CSS, external resources or references.
const elements = new Set(['g', 'svg', 'path', 'rect', 'line', 'polygon', 'polyline'])
const geometry = new Set(['d', 'transform', 'x', 'y', 'width', 'height', 'rx', 'ry',
  'x1', 'y1', 'x2', 'y2', 'stroke-width', 'points', 'viewBox'])
function serialize(svg) {
  const box = String(adaptor.getAttribute(svg, 'viewBox')).trim().split(/\s+/).map(Number)
  if (box.length !== 4 || !box.every(Number.isFinite) || box[2] <= 0 || box[3] <= 0)
    throw Error('No visible formula.')
  const [x, y, w, h] = box
  // MathJax uses 1000 SVG units per em. Leave a small margin for glyph overhang.
  const width = Math.ceil((w + 100) / 20), height = Math.ceil((h + 100) / 20)
  if (Math.max(width, height) > 8192 || width * height > 8388608)
    throw Error('Formula dimensions are too large.')
  let count = 0, shapes = 0
  function draw(node, depth) {
    if (++count > 4000 || depth > 80) throw Error('Formula is too complex.')
    const tag = adaptor.kind(node)
    if (!elements.has(tag)) throw Error('The formula needs an unsupported symbol or layout.')
    if (tag === 'path' && !adaptor.getAttribute(node, 'd')) return ''
    if (tag !== 'g' && tag !== 'svg') shapes++
    let attributes = ''
    for (let {name, value} of adaptor.allAttributes(node)) {
      if (name === 'stroke' || name === 'fill') {
        if (value === 'currentColor') value = '#111111'
        else if (value !== 'none') throw Error('Unsupported formula color.')
      } else if (geometry.has(name)) {
        if (!/^[a-zA-Z0-9 ,()+.\-]+$/.test(value) || /url|NaN|Infinity/i.test(value))
          throw Error('Invalid formula geometry.')
      } else continue
      attributes += ' ' + name + '="' + value + '"'
    }
    const children = adaptor.childNodes(node).map(child => draw(child, depth + 1)).join('')
    return '<' + tag + attributes + '>' + children + '</' + tag + '>'
  }
  const body = adaptor.childNodes(svg).map(child => draw(child, 0)).join('')
  if (!shapes) throw Error('No visible formula.')
  if (body.length > 524288) throw Error('Formula output is too large.')
  return '<svg xmlns="http://www.w3.org/2000/svg" width="' + width + 'px" height="' + height +
    'px" viewBox="' + [x - 50, y - 50, w + 100, h + 100].join(' ') + '">' + body + '</svg>'
}

globalThis.orvletTypeset = source => {
  if (source.length > 4096) throw Error('Formula is too long.')
  let tex = source.trim()
  for (const [open, close] of [['$$', '$$'], ['$', '$'], ['\\(', '\\)'], ['\\[', '\\]']]) {
    if (tex.startsWith(open) && tex.endsWith(close)) {
      tex = tex.slice(open.length, -close.length).trim()
      break
    }
  }
  if (!tex) throw Error('Enter a formula.')
  return serialize(adaptor.firstChild(doc.convert(tex, {display: true})))
}
