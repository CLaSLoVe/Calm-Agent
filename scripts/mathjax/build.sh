#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
resources="$here/../../Tests/Fixtures"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here"/package*.json "$here"/render.cjs "$work/"
cd "$work"
npm ci --ignore-scripts --no-fund --no-audit
node_modules/.bin/esbuild render.cjs --bundle --platform=browser --target=es2020 --minify --outfile=formula-renderer.js
node "$here/test.cjs" "$work/formula-renderer.js"
cp formula-renderer.js "$resources/"
{
  printf '%s\n\n' 'MathJax 3.2.2, Copyright (c) 2017-2022 The MathJax Consortium' \
    'The regression fixture bundles selected modules with a custom SVG serializer and minifies the result.'
  cat node_modules/mathjax-full/LICENSE
} > "$resources/MathJax-LICENSE.txt"
