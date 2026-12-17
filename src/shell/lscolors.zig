//! LS_COLORS styles for `fd --color`, after the lscolors 0.21.0 crate that fd 10.5.1 uses
//! (`src/lib.rs`, `src/style.rs`), and the escapes nu-ansi-term 0.50.1 writes for a style
//! (`src/ansi.rs`, write_prefix without gnu_legacy). The suffix map ends on the last
//! matching suffix, compared without ASCII case, as lscolors' map does unless two cases of
//! one suffix carry different styles.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// A color: one of the eight basic ones, a 256-color index, or red, green and blue.
const Color = union(enum) { basic: u8, fixed: u8, rgb: [3]u8 };

/// A style as nu-ansi-term holds it.
pub const Style = struct {
    bold: bool = false,
    dimmed: bool = false,
    italic: bool = false,
    underline: bool = false,
    blink: bool = false,
    reverse: bool = false,
    hidden: bool = false,
    strike: bool = false,
    fg: ?Color = null,
    bg: ?Color = null,
};

/// The indicators lscolors reads, in a fixed order, by their two-letter names.
const names = [_]Bytes{
    "no", "fi", "di", "ln", "pi", "so", "do", "bd", "cd", "or", "su", "sg",
    "st", "ow", "tw", "ex", "mi", "ca", "mh", "lc", "rc", "ec", "rs", "cl",
};

const normal = 0;
const file = 1;
const dir = 2;
const link = 3;
const orphan = 9;
const exec = 15;

/// The base every LS_COLORS value adds to (lscolors' LS_COLORS_DEFAULT).
const base = "rs=0:lc=\x1b[:rc=m:cl=\x1b[K:ex=01;32:sg=30;43:su=37;41:di=01;34:st=37;44:" ++
    "ow=34;42:tw=30;42:ln=01;36:bd=01;33:cd=01;33:do=01;35:pi=33:so=01;35:";

/// fd's DEFAULT_LS_COLORS (`src/main.rs`), vivid's 8-bit molokai theme, for an unset LS_COLORS.
pub const fd_default =
    "ow=0:or=0;38;5;16;48;5;203:no=0:ex=1;38;5;203:cd=0;38;5;203;48;5;236:" ++
    "mi=0;38;5;16;48;5;203:*~=0;38;5;243:st=0:pi=0;38;5;16;48;5;81:fi=0:di=0;38;5;81:" ++
    "so=0;38;5;16;48;5;203:bd=0;38;5;81;48;5;236:tw=0:ln=0;38;5;203:*.m=0;38;5;48:" ++
    "*.o=0;38;5;243:*.z=4;38;5;203:*.a=1;38;5;203:*.r=0;38;5;48:*.c=0;38;5;48:" ++
    "*.d=0;38;5;48:*.t=0;38;5;48:*.h=0;38;5;48:*.p=0;38;5;48:*.cc=0;38;5;48:" ++
    "*.ll=0;38;5;48:*.jl=0;38;5;48:*css=0;38;5;48:*.md=0;38;5;185:*.gz=4;38;5;203:" ++
    "*.nb=0;38;5;48:*.mn=0;38;5;48:*.go=0;38;5;48:*.xz=4;38;5;203:*.so=1;38;5;203:" ++
    "*.rb=0;38;5;48:*.pm=0;38;5;48:*.bc=0;38;5;243:*.py=0;38;5;48:*.as=0;38;5;48:" ++
    "*.pl=0;38;5;48:*.rs=0;38;5;48:*.sh=0;38;5;48:*.7z=4;38;5;203:*.ps=0;38;5;186:" ++
    "*.cs=0;38;5;48:*.el=0;38;5;48:*.rm=0;38;5;208:*.hs=0;38;5;48:*.td=0;38;5;48:" ++
    "*.ui=0;38;5;149:*.ex=0;38;5;48:*.js=0;38;5;48:*.cp=0;38;5;48:*.cr=0;38;5;48:" ++
    "*.la=0;38;5;243:*.kt=0;38;5;48:*.ml=0;38;5;48:*.vb=0;38;5;48:*.gv=0;38;5;48:" ++
    "*.lo=0;38;5;243:*.hi=0;38;5;243:*.ts=0;38;5;48:*.ko=1;38;5;203:*.hh=0;38;5;48:" ++
    "*.pp=0;38;5;48:*.di=0;38;5;48:*.bz=4;38;5;203:*.fs=0;38;5;48:*.png=0;38;5;208:" ++
    "*.zsh=0;38;5;48:*.mpg=0;38;5;208:*.pid=0;38;5;243:*.xmp=0;38;5;149:*.iso=4;38;5;203:" ++
    "*.m4v=0;38;5;208:*.dot=0;38;5;48:*.ods=0;38;5;186:*.inc=0;38;5;48:*.sxw=0;38;5;186:" ++
    "*.aif=0;38;5;208:*.git=0;38;5;243:*.gvy=0;38;5;48:*.tbz=4;38;5;203:*.log=0;38;5;243:" ++
    "*.txt=0;38;5;185:*.ico=0;38;5;208:*.csx=0;38;5;48:*.vob=0;38;5;208:*.pgm=0;38;5;208:" ++
    "*.pps=0;38;5;186:*.ics=0;38;5;186:*.img=4;38;5;203:*.fon=0;38;5;208:*.hpp=0;38;5;48:" ++
    "*.bsh=0;38;5;48:*.sql=0;38;5;48:*TODO=1:*.php=0;38;5;48:*.pkg=4;38;5;203:" ++
    "*.ps1=0;38;5;48:*.csv=0;38;5;185:*.ilg=0;38;5;243:*.ini=0;38;5;149:*.pyc=0;38;5;243:" ++
    "*.psd=0;38;5;208:*.htc=0;38;5;48:*.swp=0;38;5;243:*.mli=0;38;5;48:*hgrc=0;38;5;149:" ++
    "*.bst=0;38;5;149:*.ipp=0;38;5;48:*.fsi=0;38;5;48:*.tcl=0;38;5;48:*.exs=0;38;5;48:" ++
    "*.out=0;38;5;243:*.jar=4;38;5;203:*.xls=0;38;5;186:*.ppm=0;38;5;208:" ++
    "*.apk=4;38;5;203:*.aux=0;38;5;243:*.rpm=4;38;5;203:*.dll=1;38;5;203:" ++
    "*.eps=0;38;5;208:*.exe=1;38;5;203:*.doc=0;38;5;186:*.wma=0;38;5;208:" ++
    "*.deb=4;38;5;203:*.pod=0;38;5;48:*.ind=0;38;5;243:*.nix=0;38;5;149:*.lua=0;38;5;48:" ++
    "*.epp=0;38;5;48:*.dpr=0;38;5;48:*.htm=0;38;5;185:*.ogg=0;38;5;208:*.bin=4;38;5;203:" ++
    "*.otf=0;38;5;208:*.yml=0;38;5;149:*.pro=0;38;5;149:*.cxx=0;38;5;48:*.tex=0;38;5;48:" ++
    "*.fnt=0;38;5;208:*.erl=0;38;5;48:*.sty=0;38;5;243:*.bag=4;38;5;203:*.rst=0;38;5;185:" ++
    "*.pdf=0;38;5;186:*.pbm=0;38;5;208:*.xcf=0;38;5;208:*.clj=0;38;5;48:*.gif=0;38;5;208:" ++
    "*.rar=4;38;5;203:*.elm=0;38;5;48:*.bib=0;38;5;149:*.tsx=0;38;5;48:*.dmg=4;38;5;203:" ++
    "*.tmp=0;38;5;243:*.bcf=0;38;5;243:*.mkv=0;38;5;208:*.svg=0;38;5;208:*.cpp=0;38;5;48:" ++
    "*.vim=0;38;5;48:*.bmp=0;38;5;208:*.ltx=0;38;5;48:*.fls=0;38;5;243:*.flv=0;38;5;208:" ++
    "*.wav=0;38;5;208:*.m4a=0;38;5;208:*.mid=0;38;5;208:*.hxx=0;38;5;48:*.pas=0;38;5;48:" ++
    "*.wmv=0;38;5;208:*.tif=0;38;5;208:*.kex=0;38;5;186:*.mp4=0;38;5;208:" ++
    "*.bak=0;38;5;243:*.xlr=0;38;5;186:*.dox=0;38;5;149:*.swf=0;38;5;208:" ++
    "*.tar=4;38;5;203:*.tgz=4;38;5;203:*.cfg=0;38;5;149:*.xml=0;38;5;185:" ++
    "*.jpg=0;38;5;208:*.mir=0;38;5;48:*.sxi=0;38;5;186:*.bz2=4;38;5;203:*.odt=0;38;5;186:" ++
    "*.mov=0;38;5;208:*.toc=0;38;5;243:*.bat=1;38;5;203:*.asa=0;38;5;48:*.awk=0;38;5;48:" ++
    "*.sbt=0;38;5;48:*.vcd=4;38;5;203:*.kts=0;38;5;48:*.arj=4;38;5;203:*.blg=0;38;5;243:" ++
    "*.c++=0;38;5;48:*.odp=0;38;5;186:*.bbl=0;38;5;243:*.idx=0;38;5;243:*.com=1;38;5;203:" ++
    "*.mp3=0;38;5;208:*.avi=0;38;5;208:*.def=0;38;5;48:*.cgi=0;38;5;48:*.zip=4;38;5;203:" ++
    "*.ttf=0;38;5;208:*.ppt=0;38;5;186:*.tml=0;38;5;149:*.fsx=0;38;5;48:*.h++=0;38;5;48:" ++
    "*.rtf=0;38;5;186:*.inl=0;38;5;48:*.yaml=0;38;5;149:*.html=0;38;5;185:" ++
    "*.mpeg=0;38;5;208:*.java=0;38;5;48:*.hgrc=0;38;5;149:*.orig=0;38;5;243:" ++
    "*.conf=0;38;5;149:*.dart=0;38;5;48:*.psm1=0;38;5;48:*.rlib=0;38;5;243:" ++
    "*.fish=0;38;5;48:*.bash=0;38;5;48:*.make=0;38;5;149:*.docx=0;38;5;186:" ++
    "*.json=0;38;5;149:*.psd1=0;38;5;48:*.lisp=0;38;5;48:*.tbz2=4;38;5;203:" ++
    "*.diff=0;38;5;48:*.epub=0;38;5;186:*.xlsx=0;38;5;186:*.pptx=0;38;5;186:" ++
    "*.toml=0;38;5;149:*.h264=0;38;5;208:*.purs=0;38;5;48:*.flac=0;38;5;208:" ++
    "*.tiff=0;38;5;208:*.jpeg=0;38;5;208:*.lock=0;38;5;243:*.less=0;38;5;48:" ++
    "*.dyn_o=0;38;5;243:*.scala=0;38;5;48:*.mdown=0;38;5;185:*.shtml=0;38;5;185:" ++
    "*.class=0;38;5;243:*.cache=0;38;5;243:*.cmake=0;38;5;149:*passwd=0;38;5;149:" ++
    "*.swift=0;38;5;48:*shadow=0;38;5;149:*.xhtml=0;38;5;185:*.patch=0;38;5;48:" ++
    "*.cabal=0;38;5;48:*README=0;38;5;16;48;5;186:*.toast=4;38;5;203:*.ipynb=0;38;5;48:" ++
    "*COPYING=0;38;5;249:*.gradle=0;38;5;48:*.matlab=0;38;5;48:*.config=0;38;5;149:" ++
    "*LICENSE=0;38;5;249:*.dyn_hi=0;38;5;243:*.flake8=0;38;5;149:*.groovy=0;38;5;48:" ++
    "*INSTALL=0;38;5;16;48;5;186:*TODO.md=1:*.ignore=0;38;5;149:*Doxyfile=0;38;5;149:" ++
    "*TODO.txt=1:*setup.py=0;38;5;149:*Makefile=0;38;5;149:*.gemspec=0;38;5;149:" ++
    "*.desktop=0;38;5;149:*.rgignore=0;38;5;149:*.markdown=0;38;5;185:" ++
    "*COPYRIGHT=0;38;5;249:*configure=0;38;5;149:*.DS_Store=0;38;5;243:" ++
    "*.kdevelop=0;38;5;149:*.fdignore=0;38;5;149:*README.md=0;38;5;16;48;5;186:" ++
    "*.cmake.in=0;38;5;149:*SConscript=0;38;5;149:*CODEOWNERS=0;38;5;149:" ++
    "*.localized=0;38;5;243:*.gitignore=0;38;5;149:*Dockerfile=0;38;5;149:" ++
    "*.gitconfig=0;38;5;149:*INSTALL.md=0;38;5;16;48;5;186:" ++
    "*README.txt=0;38;5;16;48;5;186:*SConstruct=0;38;5;149:*.scons_opt=0;38;5;243:" ++
    "*.travis.yml=0;38;5;186:*.gitmodules=0;38;5;149:*.synctex.gz=0;38;5;243:" ++
    "*LICENSE-MIT=0;38;5;249:*MANIFEST.in=0;38;5;149:*Makefile.in=0;38;5;243:" ++
    "*Makefile.am=0;38;5;149:*INSTALL.txt=0;38;5;16;48;5;186:*configure.ac=0;38;5;149:" ++
    "*.applescript=0;38;5;48:*appveyor.yml=0;38;5;186:*.fdb_latexmk=0;38;5;243:" ++
    "*CONTRIBUTORS=0;38;5;16;48;5;186:*.clang-format=0;38;5;149:" ++
    "*LICENSE-APACHE=0;38;5;249:*CMakeLists.txt=0;38;5;149:*CMakeCache.txt=0;38;5;243:" ++
    "*.gitattributes=0;38;5;149:*CONTRIBUTORS.md=0;38;5;16;48;5;186:" ++
    "*.sconsign.dblite=0;38;5;243:*requirements.txt=0;38;5;149:" ++
    "*CONTRIBUTORS.txt=0;38;5;16;48;5;186:*package-lock.json=0;38;5;243:" ++
    "*.CFUserTextEncoding=0;38;5;243";

const Suffix = struct { text: Bytes, style: ?Style };

/// Styles by indicator and by file name suffix.
pub const Colors = struct {
    indicators: [names.len]?Style = @splat(null),
    suffixes: std.ArrayList(Suffix) = .empty,
    /// A regular file without a style of its own takes the `no` style.
    normal_fallback: bool = true,

    /// Builds the styles of `text` over lscolors' base, as LsColors::from_string does.
    pub fn parse(a: Allocator, text: Bytes) Allocator.Error!Colors {
        assert(text.len <= std.math.maxInt(u32));
        var c: Colors = .{};
        try c.add(a, base);
        try c.add(a, text);
        assert(c.suffixes.items.len <= text.len);
        return c;
    }

    fn add(c: *Colors, a: Allocator, text: Bytes) Allocator.Error!void {
        assert(text.len <= std.math.maxInt(u32));
        var entries = std.mem.splitScalar(u8, text, ':');
        while (entries.next()) |item| {
            var parts = std.mem.splitScalar(u8, item, '=');
            const key = parts.next() orelse continue;
            const code = parts.next() orelse continue;
            const style = parseStyle(code);
            if (key.len > 0 and key[0] == '*') {
                try c.suffixes.append(a, .{ .text = key[1..], .style = style });
                continue;
            }
            const k = for (names, 0..) |n, i| {
                if (std.mem.eql(u8, n, key)) break i;
            } else continue;
            c.indicators[k] = style;
            if (style == null and k == file) c.normal_fallback = false;
        }
        assert(c.indicators.len == names.len);
    }

    /// The style of indicator `k`, with lscolors' fallbacks.
    fn indicator(c: *const Colors, k: u32) ?Style {
        assert(k < names.len);
        assert(c.indicators.len == names.len);
        if (c.indicators[k]) |s| return s;
        const fallback: u32 = switch (k) {
            10, 11, exec, 18 => file,
            12, 13, 14 => dir,
            orphan => link,
            16 => orphan,
            else => k,
        };
        if (c.indicators[fallback]) |s| return s;
        if (k == file and !c.normal_fallback) return null;
        return c.indicators[normal];
    }

    /// The style of the directory indicator, which fd gives a path's parent.
    pub fn directory(c: *const Colors) ?Style {
        assert(c.indicators.len == names.len);
        assert(names[dir][0] == 'd');
        return c.indicator(dir);
    }

    /// The style of an entry of mode `mode` named `name`. A link whose target is missing
    /// is `dangling`.
    pub fn entry(c: *const Colors, name: Bytes, mode: u32, dangling: bool) ?Style {
        assert(name.len <= std.math.maxInt(u32));
        assert(c.suffixes.items.len <= std.math.maxInt(u32));
        const kind = mode & 0o170000;
        if (kind == 0o040000) return c.indicator(dir);
        if (kind == 0o120000) {
            if (c.indicators[orphan] != null and dangling) return c.indicator(orphan);
            return c.indicator(link);
        }
        const special: ?u32 = switch (kind) {
            0o010000 => 4,
            0o140000 => 5,
            0o060000 => 7,
            0o020000 => 8,
            else => null,
        };
        if (special) |k| return c.indicator(k);
        if (kind != 0o100000) return c.indicator(16);
        const k: u32 = blk: {
            if (c.indicators[10] != null and mode & 0o4000 != 0) break :blk 10;
            if (c.indicators[11] != null and mode & 0o2000 != 0) break :blk 11;
            if (c.indicators[exec] != null and mode & 0o111 != 0) break :blk exec;
            break :blk file;
        };
        if (k != file) return c.indicator(k);
        var i = c.suffixes.items.len;
        while (i > 0) {
            i -= 1;
            const s = c.suffixes.items[i];
            if (name.len < s.text.len) continue;
            if (std.ascii.eqlIgnoreCase(name[name.len - s.text.len ..], s.text)) return s.style;
        }
        return c.indicator(file);
    }
};

/// Parses an SGR code list as lscolors' Style::from_ansi_sequence does. Empty, `0` and `00`
/// name no style, and so does a list with a part that is no byte.
fn parseStyle(code: Bytes) ?Style {
    assert(code.len <= std.math.maxInt(u32));
    if (code.len == 0 or std.mem.eql(u8, code, "0") or std.mem.eql(u8, code, "00")) return null;
    var parts: [64]u8 = undefined;
    var n: u32 = 0;
    var it = std.mem.splitScalar(u8, code, ';');
    while (it.next()) |part| {
        if (n == parts.len) return null;
        parts[n] = std.fmt.parseInt(u8, part, 10) catch return null;
        n += 1;
    }
    var s: Style = .{};
    var i: u32 = 0;
    while (i < n) {
        const v = parts[i];
        i += 1;
        if (v == 38 or v == 48 or v == 58) {
            const color = extended(parts[0..n], &i) orelse break;
            if (v == 38) s.fg = color;
            if (v == 48) s.bg = color;
            continue;
        }
        attribute(&s, v);
    }
    assert(i <= n + 4);
    return s;
}

/// Reads `5;N` or `2;R;G;B` after 38, 48 or 58 at `i.*`. Null ends the parse, as lscolors
/// stops at a short color.
fn extended(parts: []const u8, i: *u32) ?Color {
    assert(i.* <= parts.len);
    assert(parts.len <= 64);
    if (i.* + 2 > parts.len) return null;
    const kind = parts[i.*];
    i.* += 2;
    if (kind == 5) return .{ .fixed = parts[i.* - 1] };
    if (kind != 2 or i.* + 2 > parts.len) return null;
    const rgb: [3]u8 = .{ parts[i.* - 1], parts[i.*], parts[i.* + 1] };
    i.* += 2;
    return .{ .rgb = rgb };
}

/// Applies one SGR code other than an extended color.
fn attribute(s: *Style, v: u8) void {
    assert(v != 38);
    assert(v != 48);
    switch (v) {
        0 => s.* = .{ .fg = s.fg, .bg = s.bg },
        1 => s.bold = true,
        2 => s.dimmed = true,
        3 => s.italic = true,
        4 => s.underline = true,
        5, 6 => s.blink = true,
        7 => s.reverse = true,
        8 => s.hidden = true,
        9 => s.strike = true,
        22 => {
            s.bold = false;
            s.dimmed = false;
        },
        23 => s.italic = false,
        24 => s.underline = false,
        25 => s.blink = false,
        27 => s.reverse = false,
        28 => s.hidden = false,
        29 => s.strike = false,
        30...37 => s.fg = .{ .basic = v - 30 },
        39 => s.fg = null,
        40...47 => s.bg = .{ .basic = v - 40 },
        49 => s.bg = null,
        // lscolors' bright colors become nu-ansi-term's fixed colors 8 to 15.
        90...97 => s.fg = .{ .fixed = v - 90 + 8 },
        100...107 => s.bg = .{ .fixed = v - 100 + 8 },
        else => {},
    }
}

/// Writes the escape that starts `style`, or nothing for a plain one.
pub fn prefix(a: Allocator, out: *std.ArrayList(u8), style: Style) Allocator.Error!void {
    assert(out.items.len <= std.math.maxInt(u32));
    if (plain(style)) return;
    const flags = [_]struct { bool, u8 }{
        .{ style.bold, '1' },      .{ style.dimmed, '2' }, .{ style.italic, '3' },
        .{ style.underline, '4' }, .{ style.blink, '5' },  .{ style.reverse, '7' },
        .{ style.hidden, '8' },    .{ style.strike, '9' },
    };
    const start: u32 = @intCast(out.items.len);
    try out.appendSlice(a, "\x1b[");
    for (flags) |f| if (f[0]) {
        if (out.items.len > start + 2) try out.append(a, ';');
        try out.append(a, f[1]);
    };
    if (style.bg) |c| try colorCode(a, out, c, start, '4');
    if (style.fg) |c| try colorCode(a, out, c, start, '3');
    try out.append(a, 'm');
    assert(out.items.len > start + 3);
}

/// Writes the escape that ends `style`, or nothing for a plain one.
pub fn suffix(a: Allocator, out: *std.ArrayList(u8), style: Style) Allocator.Error!void {
    assert(out.items.len <= std.math.maxInt(u32));
    if (plain(style)) return;
    try out.appendSlice(a, "\x1b[0m");
    assert(out.items.len >= 4);
}

fn plain(s: Style) bool {
    if (s.fg) |c| if (c == .basic) assert(c.basic < 8);
    if (s.bg) |c| if (c == .basic) assert(c.basic < 8);
    const flags = s.bold or s.dimmed or s.italic or s.underline or s.blink or s.reverse;
    return !flags and !s.hidden and !s.strike and s.fg == null and s.bg == null;
}

/// Writes a color as nu-ansi-term does: `3N` or `4N`, `38;5;N`, or `38;2;R;G;B`.
fn colorCode(
    a: Allocator,
    out: *std.ArrayList(u8),
    c: Color,
    start: u32,
    lead: u8,
) Allocator.Error!void {
    assert(lead == '3' or lead == '4');
    assert(out.items.len >= start + 2);
    if (out.items.len > start + 2) try out.append(a, ';');
    var buf: [24]u8 = undefined;
    const text = switch (c) {
        .basic => |n| std.fmt.bufPrint(&buf, "{c}{d}", .{ lead, n }),
        .fixed => |n| std.fmt.bufPrint(&buf, "{c}8;5;{d}", .{ lead, n }),
        .rgb => |v| std.fmt.bufPrint(&buf, "{c}8;2;{d};{d};{d}", .{ lead, v[0], v[1], v[2] }),
    } catch unreachable;
    try out.appendSlice(a, text);
}
