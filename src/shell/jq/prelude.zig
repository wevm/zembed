//! The builtins jq 1.7.1 defines in jq itself (src/builtin.jq), rewritten where this jq
//! lacks a native that the original uses. The program text follows these definitions, so
//! a definition of its own shadows one of them.
pub const text =
    \\def select(f): if f then . else empty end;
    \\def values: select(. != null);
    \\def nulls: select(. == null);
    \\def booleans: select(type == "boolean");
    \\def numbers: select(type == "number");
    \\def strings: select(type == "string");
    \\def arrays: select(type == "array");
    \\def objects: select(type == "object");
    \\def iterables: select(type|. == "array" or . == "object");
    \\def scalars: select(type|. != "array" and . != "object");
    \\def recurse(f; cond): def r: ., (f | select(cond) | r); r;
    \\def recurse(f): def r: ., (f | r); r;
    \\def recurse: recurse(.[]?);
    \\def map(f): [.[] | f];
    \\def to_entries: [keys_unsorted[] as $k | {key: $k, value: .[$k]}];
    \\def from_entries: reduce .[] as $x ({};
    \\    . + { ($x | if type == "object" then (if has("key") then .key elif has("k") then .k
    \\      elif has("name") then .name elif has("Name") then .Name elif has("Key") then .Key
    \\      else .K end) else . end | if type == "string" then . else tojson end):
    \\      ($x | if type == "object" then (if has("value") then .value elif has("v") then .v
    \\      else .Value end) else null end) });
    \\def with_entries(f): to_entries | map(f) | from_entries;
    \\def add(f): reduce f as $x (null; . + $x);
    \\def add: reduce .[] as $x (null; . + $x);
    \\def first(f): label $__first | (f | ., break $__first);
    \\def last(f): reduce f as $x (null; $x);
    \\def first: .[0];
    \\def isempty(g): first((g | false), true);
    \\def any(g; cond): isempty(first(g | cond or empty)) | not;
    \\def any(f): reduce (.[] | f) as $x (false; . or $x);
    \\def any: reduce .[] as $x (false; . or $x);
    \\def all(g; cond): isempty(first(g | cond and empty));
    \\def all(f): reduce (.[] | f) as $x (true; . and $x);
    \\def all: reduce .[] as $x (true; . and $x);
    \\def last: .[-1];
    \\def limit($n; f): if $n > 0 then label $__limit | foreach f as $item (0; . + 1;
    \\    $item, if . >= $n then break $__limit else empty end) elif $n == 0 then empty else f end;
    \\def until(cond; update): def _until: if cond then . else (update | _until) end; _until;
    \\def while(cond; update): def _while: if cond then ., (update | _while) else empty end;
    \\    _while;
    \\def repeat(f): def _repeat: ., (f | _repeat); _repeat;
    \\def range($x): range(0; $x);
    \\def in(xs): . as $x | xs | has($x);
    \\def inside(xs): . as $x | xs | contains($x);
    \\def combinations(n): . as $dot | [range(n)] | map($dot) | combinations;
    \\def combinations: if length == 0 then [] else .[0][] as $x | (.[1:] | combinations) as $w
    \\    | [$x] + $w end;
    \\def env: $ENV;
    \\def join($x): reduce .[] as $i (null; (if . == null then "" else . + $x end) +
    \\    ($i | if . == null then "" elif type == "string" then . else tojson end)) // "";
    \\def sort_by(f): _sort_by_impl(map([f]));
    \\def group_by(f): _group_by_impl(map([f]));
    \\def unique_by(f): [group_by(f)[] | .[0]];
    \\def min_by(f): _min_by_impl(map([f]));
    \\def max_by(f): _max_by_impl(map([f]));
    \\def index($i): indices($i) | .[0];
    \\def rindex($i): indices($i) | .[-1:][0];
    \\def paths(node_filter): . as $dot | paths
    \\    | select(. as $p | $dot | getpath($p) | node_filter);
    \\def paths: path(..) | select(length > 0);
    \\def leaf_paths: paths(scalars);
    \\def del(f): delpaths([path(f)]);
    \\def pick(pathexps): . as $top | reduce path(pathexps) as $p (null;
    \\    setpath($p; $top | getpath($p)));
    \\def to_array: if type == "array" then . else [.] end;
    \\def todate: strftime("%Y-%m-%dT%H:%M:%SZ");
    \\def fromdateiso8601: strptime("%Y-%m-%dT%H:%M:%SZ") | mktime;
    \\def fromdate: fromdateiso8601;
    \\def todateiso8601: strftime("%Y-%m-%dT%H:%M:%SZ");
    \\def date: todate;
    \\def dateadd(u; n): . + n;
    \\def datesub(u; n): . - n;
    \\def ascii: [.] | implode;
    \\def tostream: path(def r: (.[]? | r), .; r) as $p | getpath($p)
    \\    | reduce path(.[]?) as $q ([$p, .]; [$p + $q]);
    \\def transpose: if . == [] then [] else . as $in | (map(length) | max) as $max
    \\    | [range(0; $max) as $j | [range(0; $in | length) as $i | $in[$i][$j]]] end;
    \\def IN(src; s): any(src == s; .);
    \\def IN(s): any(s == .; .);
    \\def ltrimstr_($x): ltrimstr($x);
    \\def debug(msg): (msg | debug | empty), .;
    \\def error(msg): msg | error;
    \\def nth($n; f): if $n < 0 then error("Out of bounds negative array index")
    \\    else last(limit($n + 1; f)) end;
    \\def nth($n): .[$n];
    \\def flatten($x): if $x < 0 then error("flatten depth must not be negative") else
    \\    reduce .[] as $i ([]; if $i | type == "array" and $x > 0 then . + ($i | flatten($x - 1))
    \\    else . + [$i] end) end;
    \\def flatten: flatten(1e9);
    \\def inputs: def r: (input | ., r); try r catch (if . == "No more inputs" then empty
    \\    else error end);
    \\def halt_error: halt_error(5);
    \\def getpath_(p): getpath(p);
    \\def match(re; mode): _match_impl(re; mode; false) | .[];
    \\def match($val): ($val | type) as $vt | if $vt == "string" then match($val; null)
    \\    elif $vt == "array" and ($val | length) > 1 then match($val[0]; $val[1])
    \\    elif $vt == "array" and ($val | length) > 0 then match($val[0]; null)
    \\    else error($vt + " not a string or array") end;
    \\def test(re; mode): _match_impl(re; mode; true);
    \\def test($val): ($val | type) as $vt | if $vt == "string" then test($val; null)
    \\    elif $vt == "array" and ($val | length) > 1 then test($val[0]; $val[1])
    \\    elif $vt == "array" and ($val | length) > 0 then test($val[0]; null)
    \\    else error($vt + " not a string or array") end;
    \\def capture(re; mods): match(re; mods) | reduce (.captures | .[] | select(.name != null)
    \\    | {(.name): .string}) as $pair ({}; . + $pair);
    \\def capture($val): ($val | type) as $vt | if $vt == "string" then capture($val; null)
    \\    elif $vt == "array" and ($val | length) > 1 then capture($val[0]; $val[1])
    \\    elif $vt == "array" and ($val | length) > 0 then capture($val[0]; null)
    \\    else error($vt + " not a string or array") end;
    \\def scan($re; $flags): match($re; "g" + ($flags // "")) | if (.captures | length) > 0
    \\    then [.captures | .[] | .string] else .string end;
    \\def scan($re): scan($re; null);
    \\def split($re; flags): . as $s
    \\    | [match($re; "g" + (flags // "")) | (.offset, .offset + .length)] as $ms
    \\    | [0] + $ms + [$s | length] | [range(0; length; 2) as $i | .[$i:$i + 2]]
    \\    | map($s[.[0]:.[1]]);
    \\def splits($re; flags): split($re; flags) | .[];
    \\def splits($re): splits($re; null);
    \\def ascii_(x): x;
    \\def _assign(paths; value): value as $v | reduce path(paths) as $p (.; setpath($p; $v));
    \\def _modify(paths; update): reduce path(paths) as $p ([., []]; . as [$x, $d]
    \\    | label $__mod | (setpath([0] + $p; $x | getpath($p) | update)
    \\    | ., break $__mod), [$x, $d + [$p]]) | . as [$x, $d] | $x | delpaths($d);
    \\def _addeq(p; v): v as $x | _modify(p; . + $x);
    \\def _subeq(p; v): v as $x | _modify(p; . - $x);
    \\def _muleq(p; v): v as $x | _modify(p; . * $x);
    \\def _diveq(p; v): v as $x | _modify(p; . / $x);
    \\def _modeq(p; v): v as $x | _modify(p; . % $x);
    \\def _alteq(p; v): v as $x | _modify(p; . // $x);
    \\def map_values(f): .[] |= f;
    \\def walk(f): def w: if type == "object" then map_values(w) elif type == "array"
    \\    then map(w) else . end | f; w;
    \\def INDEX(stream; idx_expr):
    \\    reduce stream as $row ({}; .[$row | idx_expr | tostring] |= $row);
    \\def INDEX(idx_expr): INDEX(.[]; idx_expr);
    \\def sub($re; str; $flags): . as $in | [match($re; $flags)] as $ms
    \\    | if ($ms | length) == 0 then $in else
    \\    reduce $ms[] as $m ({s: "", at: 0};
    \\      ($m.captures | map(select(.name != null) | {key: .name, value: .string})
    \\        | from_entries) as $c
    \\      | .s += $in[.at:$m.offset] + ($c | str) | .at = $m.offset + $m.length)
    \\    | .s + $in[.at:] end;
    \\def sub($re; str): sub($re; str; "");
    \\def gsub($re; str; $flags): sub($re; str; $flags + "g");
    \\def gsub($re; str): sub($re; str; "g");
    \\def getpath_or_null(p): getpath(p);
    \\
;
