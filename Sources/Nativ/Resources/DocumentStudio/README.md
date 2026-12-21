# Charts and diagrams for Documents

`document.html` and `document.js` draw a draft for the working view and single charts and diagrams for the
Word file. They run in a web view that loads nothing from a network.

| File | Package | Version | License | sha256 |
| --- | --- | --- | --- | --- |
| `mermaid.min.js` | `mermaid` (npm), `dist/mermaid.min.js` | 13.0.0 | MIT, `LICENSE-mermaid.txt`, `NOTICES-mermaid.txt` | `bf855332d909c8a5ec994c173e012110dea009ff1fc5d562cd736a76d4971bc5` |
| `echarts.min.js` | `echarts` (npm), `dist/echarts.min.js` | 6.1.0 | Apache-2.0, `LICENSE-echarts.txt`, `NOTICE-echarts.txt` | `b66b25aeb4df84e33199dc21694014d336d222cbd9deb0e5a7c14bd6aa0d0fd0` |

To update one: download the package from the npm registry, check the `integrity` the registry gives for it,
copy the file and its license files here, and change the version and sha256 in this table.
`scripts/tests/test_document_studio_resources.py` checks the files against this table.
