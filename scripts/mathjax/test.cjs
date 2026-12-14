const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')
const file = process.argv[2] || __dirname + '/../../Tests/Fixtures/formula-renderer.js'
const scope = Object.create(null)
vm.runInNewContext(fs.readFileSync(file, 'utf8'), scope)
const render = scope.orvletTypeset
for (const tex of [
  '\\overbrace{x+y}^{a}', '\\lim_{x\\to0}\\frac{\\sin x}{x}',
  'E = mc^2', '\\sqrt{x^2 + y^2}', '\\frac{a+b}{2}', '\\int_0^1 x^2\\,dx',
  '\\begin{pmatrix}a&b\\\\c&d\\end{pmatrix}', '\\sum_{i=0}^n \\alpha_i',
  '\\begin{aligned}x&=y\\\\z&=t\\end{aligned}', '\\text{<script>}'
]) {
  const svg = render(tex)
  assert.match(svg, /^<svg xmlns="http:\/\/www.w3.org\/2000\/svg" width="\d+px" height="\d+px" viewBox="/)
  assert.match(svg, /<path d="M/)
  assert.doesNotMatch(svg, /<text|<use|<script|<image|href|style=|font-|currentColor|NaN|Infinity/)
}
for (const tex of ['$$x^2$$', '$x^2$', '\\( x^2 \\)', '\\[x^2\\]'])
  assert.equal(render(tex), render('x^2'))
for (const tex of ['', 'x_{', '\\unknown{x}', '\\href{https://example.invalid}{x}',
  '\\require{html}', '\\text{测试}', 'a'.repeat(4097), '\\rule{10000em}{1em}'])
  assert.throws(() => render(tex), undefined, tex)
console.log('Offline TeX/SVG checks passed')
