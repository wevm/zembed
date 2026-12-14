# URL host mapping

The Web and Node images use the [Unicode 18.0.0](https://www.unicode.org/Public/18.0.0/)
tables under the [Unicode license](LICENSE-Unicode). Normal builds consume `data.js` offline.
The generator uses Node 26 with Unicode 17 to compute exceptions to the realm's NFKC and lowercase operations.

```sh
# Fetch the five inputs in an empty directory, then run from the repository root.
dir=output/idna
mkdir -p "$dir"
base=https://www.unicode.org/Public/18.0.0
curl -fsS "$base/idna/IdnaMappingTable.txt" -o "$dir/IdnaMappingTable.txt"
for name in BidiClass JoiningType GeneralCategory CombiningClass; do
  curl -fsS "$base/ucd/extracted/Derived$name.txt" -o "$dir/Derived$name.txt"
done
node src/lib/idna/generate.mjs "$dir" > "$dir/data.js"
cmp "$dir/data.js" src/lib/idna/data.js
```
