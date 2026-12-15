# zembed user manual

TanStack Start serves the full manual at `/`. Zyzz compiles its styles. The Vite build reads the Markdown once for HTML and MiniSearch. The Worker serves the original chapters with absolute links for agents.

```sh
# Run from site/ with Node 24 or later.
pnpm install --frozen-lockfile
pnpm dev
```

## Edit a section

`src/contents.json` sets the order and permanent section IDs. Each ID names one file in `src/content/`. Its heading labels the sidebar, search and agent directory. Finish with a blockquote: a bold label, a blank line and a margin note. Link sections with `#id`.

Place adjacent `js`, `zig` and `rust` fences under one example to create host tabs. Keep shared output below the fences. Separate independent blocks with prose. The Markdown response includes all three languages.

Explain the concept or API first. Keep scenarios inside examples that follow the explanation. Start each example with `**Example: short title.**` and keep its inputs, code and expected output together. The introduction describes the sandbox. Program details belong in the program guides.

## Check the Worker

```sh
# Build before the HTTP tests. They start a local preview of the built Worker.
pnpm check:types
pnpm build
pnpm test
```

Browsers follow `/docs/restore` to `/#restore`. Agents and terminal clients receive the chapter as Markdown. `/docs/restore.md` requests Markdown directly. `/llms.txt` lists the chapters and `/llms-full.txt` contains them all.

Search and content negotiation follow `wevm/ondine` at `51ba8db` (`site/src/Search.ts` and `site/src/entry.server.ts`). See `LICENSE-ondine` and `public/plexlicense`.
