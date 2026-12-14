# Advertising domain data

`Orvlet/Resources/adblock-rules.json` includes a domain-only snapshot of Peter Lowe’s ad and tracking server list, retrieved on 2026-11-01 and transformed into WebKit content-blocking rules. The list is maintained by Peter Lowe, https://pgl.yoyo.org/as/ . Its published permission allows combining and republishing the list (see the “submit a hostname” section of that page). Orvlet-specific cosmetic and YouTube endpoint rules are separate additions.

Source: https://pgl.yoyo.org/adservers/serverlist.php?hostformat=nohtml&showintro=0&mimetype=plaintext

Domain count: 3561

These rules run only in Orvlet’s built-in browser. They do not alter system DNS, hosts files, external browsers, or proxy settings. This is a bundled snapshot, not a claim of automatic updates or universal ad removal.

# MathJax (test fixture only)

`Tests/Fixtures/formula-renderer.js` bundles MathJax 3.2.2 from [mathjax-full](https://github.com/mathjax/MathJax-src/tree/3.2.2), © The MathJax Consortium, under the [Apache License 2.0](Tests/Fixtures/MathJax-LICENSE.txt). The bundle selects TeX and SVG modules, adds Orvlet’s geometry serializer, and is minified. Run `scripts/mathjax/build.sh` to regenerate it.

# Python

WebKit builds include the CPython 3.13.18 runtime from [Astral python-build-standalone](https://github.com/astral-sh/python-build-standalone/releases/tag/20261208). Each architecture includes the Python license in lib/python3.13/LICENSE.txt. The download and verification manifest is scripts/bundle_python.py. Project libraries are separately selected and pinned by each project.

## Sparkle 2.11.0

The macOS WebKit build embeds [Sparkle](https://github.com/sparkle-project/Sparkle/releases/tag/2.11.0).
Its license and third-party notices are included in the application at
`Contents/Resources/Sparkle-LICENSE.txt`.
