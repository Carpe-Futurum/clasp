**What this changes**

**How it was tested**
- [ ] `python -m unittest discover -s tests -v`
- [ ] `node tests/test_page.mjs`
- [ ] Tried in the browser with a throwaway `--vault-dir`

**What a user will notice**

**Checklist**
- [ ] No plaintext, password or key reaches disk or the server
- [ ] Existing vaults still open (or the migration is described above)
- [ ] No real session text, vault file or API key in this pull request
