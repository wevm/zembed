# zembed user manual

TanStack Start serves the full manual at `/`. Zyzz compiles its styles. The Vite build reads the Markdown once for HTML and MiniSearch. The Worker serves the original chapters with absolute links for agents.

```sh
# Run from site/ with Node 24 or later.
pnpm install --frozen-lockfile
pnpm dev
```

## Edit a section

`src/contents.json` sets the order, labels and permanent section IDs. Each ID names one file in `src/content/`. Start with a title and finish with a blockquote: a bold label, a blank line and a margin note. Link sections with `#id`.

Explain the concept or API first. Keep scenarios inside examples that follow the explanation. Start each example with `**Example: short title.**` and keep its inputs, code and expected output together. The introduction describes the OS. Program details belong in the program guides.

## Check the Worker

```sh
# Build before the HTTP tests. They start a local preview of the built Worker.
pnpm check:types
pnpm build
pnpm test
```

Browsers follow `/docs/restore` to `/#restore`. Agents and terminal clients receive the chapter as Markdown. `/docs/restore.md` requests Markdown directly. `/llms.txt` lists the chapters and `/llms-full.txt` contains them all.

Search and content negotiation follow `wevm/ondine` at `51ba8db` (`site/src/Search.ts` and `site/src/entry.server.ts`). See `LICENSE-ondine` and `public/plexlicense`.
