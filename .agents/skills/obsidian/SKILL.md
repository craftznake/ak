---
name: obsidian
description: Read, search, create, update, append to, move and delete notes in the user's Obsidian vaults (Grab, Craftznake, daily) with the `obsidian` CLI, and handle obsidian:// links. Use when the user mentions Obsidian, a vault, a note, the daily note, or pastes an obsidian://open URL.
argument-hint: <note, vault, or obsidian:// link>
---

# Obsidian

The `obsidian` CLI controls the running Obsidian app.
Run `obsidian help` or `obsidian help <command>` to see every command.

## Vaults

Run `obsidian vaults verbose` to list the vault names and their paths on disk. Always pass `vault=<name>`
before the command. Use `obsidian vault=<name> vault info=path` to find the folder on disk.

## Before you start

The CLI needs the app to be running. If it prints `unable to find Obsidian`:

```sh
open -a Obsidian && sleep 5
```

## Gotchas (checked against the real CLI)

1. **Errors still exit with code 0, and they print to stdout.** Check the output yourself:
   `out=$(obsidian ...); case "$out" in Error:*) echo "$out"; exit 1;; esac`
2. **`create` on a file that already exists does not fail.** It makes `Name 1.md`. Pass `overwrite`
   to replace the file, or run `obsidian file path=...` first to see if it exists.
3. **`path=` is the exact path relative to the vault, including `.md`. `file=` is resolved like a
   wikilink** (just the name, with no folder or extension). Use `path=` when you are writing.
4. **`content=` always turns `\n` into a newline and `\t` into a tab.** There's no way to pass a
   literal `\n`, so code examples like `printf("a\nb")` get broken. For text like that, edit the file on
   disk instead (see "Edit part of a note").
5. Arguments are `key=value`. Quote any value that has spaces: `path="0.Inbox/My Note.md"`.
   Shell `$(...)` with real newlines works fine for `content=`.
6. In `search`, `foo:bar` is read as an operator. Wrap it in quotes: `query='"tracing::debug"'`.

## obsidian:// links

`obsidian://open?vault=Grab&file=0.Inbox%2FKnife%20-%20road%20to%20cleancode`
→ URL-decode `file`, then add `.md`. That gives `vault=Grab path="0.Inbox/Knife - road to cleancode.md"`.

```sh
python3 -c 'import sys,urllib.parse as u;q=u.parse_qs(u.urlparse(sys.argv[1]).query);print(q["vault"][0], q["file"][0]+".md")' "$URL"
```

## Read and find

```sh
obsidian vault=Grab read path="0.Inbox/Note.md"
obsidian vault=Grab file path="0.Inbox/Note.md"          # metadata; also tells you if the file exists
obsidian vault=Grab files folder=0.Inbox                  # list files
obsidian vault=Grab outline path="..." format=md          # headings only
obsidian vault=Grab search query="road" path=0.Inbox limit=10 format=json
obsidian vault=Grab search:context query="kubeconfig" limit=5   # file:line: text
obsidian vault=Grab property:read path="..." name=status
obsidian vault=Grab backlinks path="..."   |  links path="..."  |  tags path="..."
obsidian vault=Grab recents                               # recently opened files
obsidian vault=daily daily:read                           # today's daily note
```

To read a large note, you can also read the file on disk. That lets you pick line ranges.

## Create

```sh
body=$(cat <<'EOF'
# Title

Some text.

## Notes
- first
EOF
)
obsidian vault=Grab create path="0.Inbox/New Note.md" content="$body"
obsidian vault=Grab create path="0.Inbox/New Note.md" content="$body" overwrite   # replace it entirely
obsidian vault=Grab create path="0.Inbox/New Note.md" template="<template name>"
```

## Update

**Add to the end of the note or of one section** (this is the safest way to update):

```sh
obsidian vault=Grab append  path="..." content="- new item"
obsidian vault=Grab append  path="..." heading="Notes" content="- new item"   # adds to the end of the "## Notes" section
obsidian vault=Grab prepend path="..." content="..."                          # adds after the frontmatter
obsidian vault=daily daily:append content="- [ ] follow up"
```

**Frontmatter properties:**

```sh
obsidian vault=Grab property:set    path="..." name=status value=done
obsidian vault=Grab property:set    path="..." name=tags value="rust, refactor" type=list
obsidian vault=Grab property:remove path="..." name=status
```

**Tasks:** `obsidian vault=Grab tasks path="..." verbose` lists them with line numbers, then
`obsidian vault=Grab task ref="0.Inbox/Note.md:12" done` (or `toggle` / `todo`).

**Edit part of a note** (replacing a paragraph, fixing a line, or anything with a literal `\n`):
the CLI has no find/replace. Edit `<vault path>/<path>` on disk directly with an exact-text edit.
Obsidian picks up the change right away. To rewrite the whole note, use `create ... overwrite`.

## Move, rename, delete, open

```sh
obsidian vault=Grab move   path="0.Inbox/Note.md" to="Projects/Note.md"   # links are updated
obsidian vault=Grab rename path="0.Inbox/Note.md" name="Better Name"
obsidian vault=Grab delete path="0.Inbox/Note.md"            # goes to the trash
obsidian vault=Grab open   path="0.Inbox/Note.md" newtab     # show it to the user in the app
```

Use `move` and `rename` instead of `mv` so Obsidian updates the wikilinks.
Use `permanent` on delete only for scratch files you created yourself.

## Safety

- Read a note before you overwrite it. Prefer `append`, a section `heading=`, or a small on-disk edit
  over rewriting the whole note.
- Ask before deleting or overwriting the user's notes, and before running `eval`, `plugin:*`,
  `theme:*` or `sync`.
- If you made a mistake: `obsidian vault=<name> history path="..."`, then
  `obsidian vault=<name> history:restore path="..." version=<n>`.
