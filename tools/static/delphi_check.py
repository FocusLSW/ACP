#!/usr/bin/env python3
"""Lightweight static checker for Delphi (Object Pascal) sources.

This is NOT a compiler.  It approximates a handful of checks that dcc would
perform so that obvious compile errors can be spotted on a machine without
Delphi.  Passing this checker says nothing about whether the code compiles.

Checks:
  T  tokenizer: unterminated string literals, unterminated comments,
     Delphi 12 multi-line strings (''')
  C  conditional compilation ({$IFDEF}/{$IFNDEF}/{$IF}/{$IFOPT}/{$ELSE}/{$ENDIF})
     is evaluated for a configurable define set; unbalanced directives reported
  B  block pairing: begin/try/case/asm/record/class/object/interface ... end,
     repeat ... until, try must contain exactly one finally/except
  S  unit structure: unit/program/library header, interface/implementation
     order, final 'end.', unit name == file name
  U  uses clauses: comma/semicolon syntax, duplicate units, 'in' paths exist
  F  E2169: field declared after a method/property in the same visibility
     section of a class/record (without an intervening visibility/var keyword)
  M  methods: every method declared in a class (non-abstract, non-external,
     non-interface) has an implementation; every implemented TClass.Method is
     declared; parameter kinds/types/count, result type, class-ness match;
     overloads carry 'overload'
  R  interface-section routines (non-method) are implemented
  P  property accessors (read/write) name a member of the class or of a known
     ancestor in the same unit (skipped when an ancestor is outside the unit)
  V  inline 'var'/'const' declarations inside statement blocks and 'for var'
  I  RTL identifier -> unit heuristics: identifier used but its RTL unit is not
     in the unit's own uses clauses (Delphi uses are not transitive)

Usage:
  delphi_check.py [--define X ...] [--search DIR ...] FILE_OR_DIR ...
Exit code: 0 no errors, 1 errors found (warnings do not affect exit code).
"""
import argparse
import os
import re
import sys
from collections import defaultdict

KEYWORDS = set('''
and array as asm begin case class const constructor destructor dispinterface div do
downto else end except exports file finalization finally for function goto if
implementation in inherited initialization inline interface is label library mod
nil not object of or packed procedure program property raise record repeat
resourcestring set shl shr string then threadvar to try type unit until uses var
while with xor operator
'''.split())

DIRECTIVE_WORDS = set('''
abstract assembler cdecl default deprecated dynamic export external far final
forward implements index inline library local message name near nodefault overload
override pascal platform private protected public published read readonly register
reintroduce resident safecall static stdcall stored strict unsafe varargs virtual
write writeonly experimental winapi
'''.split())


class Tok:
    __slots__ = ('kind', 'text', 'low', 'line', 'col')

    def __init__(self, kind, text, line, col):
        self.kind = kind          # id, kw, str, num, sym, dir
        self.text = text
        self.low = text.lower()
        self.line = line
        self.col = col

    def __repr__(self):
        return '%s:%r@%d' % (self.kind, self.text, self.line)


class Report:
    def __init__(self):
        self.items = []

    def add(self, sev, code, path, line, msg):
        self.items.append((sev, code, path, line, msg))


# ---------------------------------------------------------------------------
# tokenizer
# ---------------------------------------------------------------------------

def tokenize(src, path, rep):
    toks = []
    i = 0
    n = len(src)
    line = 1
    lstart = 0
    while i < n:
        c = src[i]
        if c == '\n':
            line += 1
            i += 1
            lstart = i
            continue
        if c in ' \t\r\f﻿':
            i += 1
            continue
        col = i - lstart + 1
        if c == '/' and i + 1 < n and src[i + 1] == '/':
            j = src.find('\n', i)
            i = n if j < 0 else j
            continue
        if c == '{':
            j = src.find('}', i + 1)
            if j < 0:
                rep.add('ERROR', 'T', path, line, 'unterminated { comment')
                break
            body = src[i:j + 1]
            if body.startswith('{$'):
                toks.append(Tok('dir', body, line, col))
            line += body.count('\n')
            if '\n' in body:
                lstart = i + body.rfind('\n') + 1
            i = j + 1
            continue
        if c == '(' and i + 1 < n and src[i + 1] == '*':
            j = src.find('*)', i + 2)
            if j < 0:
                rep.add('ERROR', 'T', path, line, 'unterminated (* comment')
                break
            body = src[i:j + 2]
            if body.startswith('(*$'):
                toks.append(Tok('dir', '{' + body[2:-2] + '}', line, col))
            line += body.count('\n')
            if '\n' in body:
                lstart = i + body.rfind('\n') + 1
            i = j + 2
            continue
        if c == "'" or c == '#':
            # string literal possibly mixed with #nn char codes
            j = i
            text = []
            if src.startswith("'''", i) and (i + 3 < n and src[i + 3] in '\r\n'):
                rep.add('ERROR', 'T', path, line,
                        "Delphi 12 multi-line string literal (''') not allowed for 11.3 target")
            while j < n and (src[j] == "'" or src[j] == '#'):
                if src[j] == "'":
                    k = j + 1
                    while True:
                        if k >= n or src[k] == '\n':
                            rep.add('ERROR', 'T', path, line, 'unterminated string literal')
                            k = min(k, n)
                            break
                        if src[k] == "'":
                            if k + 1 < n and src[k + 1] == "'":
                                k += 2
                                continue
                            k += 1
                            break
                        k += 1
                    text.append(src[j:k])
                    j = k
                else:
                    m = re.match(r'#(\$[0-9A-Fa-f]+|[0-9]+)', src[j:])
                    if not m:
                        break
                    text.append(m.group(0))
                    j += len(m.group(0))
            toks.append(Tok('str', ''.join(text), line, col))
            i = j
            continue
        if c.isalpha() or c == '_' or c == '&':
            m = re.match(r'&?[A-Za-z_][A-Za-z0-9_]*', src[i:])
            if not m:
                toks.append(Tok('sym', c, line, col))
                i += 1
                continue
            w = m.group(0)
            if w.startswith('&'):
                toks.append(Tok('id', w[1:], line, col))
            elif w.lower() in KEYWORDS:
                toks.append(Tok('kw', w, line, col))
            else:
                toks.append(Tok('id', w, line, col))
            i += len(w)
            continue
        if c.isdigit() or (c == '$' and i + 1 < n and src[i + 1] in '0123456789abcdefABCDEF'):
            m = re.match(r'\$[0-9A-Fa-f_]+|%[01_]+|[0-9][0-9_]*(\.[0-9]+)?([eE][+-]?[0-9]+)?', src[i:])
            toks.append(Tok('num', m.group(0), line, col))
            i += len(m.group(0))
            continue
        for s in (':=', '..', '<=', '>=', '<>', '(.', '.)'):
            if src.startswith(s, i):
                toks.append(Tok('sym', s, line, col))
                i += len(s)
                break
        else:
            toks.append(Tok('sym', c, line, col))
            i += 1
    return toks


# ---------------------------------------------------------------------------
# conditional compilation
# ---------------------------------------------------------------------------

def eval_if(expr, defines):
    e = expr
    e = re.sub(r'(?i)defined\s*\(\s*([A-Za-z_0-9]+)\s*\)',
               lambda m: ' True ' if m.group(1).upper() in defines else ' False ', e)
    e = re.sub(r'(?i)declared\s*\(\s*[A-Za-z_0-9.]+\s*\)', ' True ', e)
    e = re.sub(r'(?i)\bCompilerVersion\b', '35.0', e)
    e = re.sub(r'(?i)\bRTLVersion\b', '35.0', e)
    e = re.sub(r'(?i)\band\b', ' and ', e)
    e = re.sub(r'(?i)\bor\b', ' or ', e)
    e = re.sub(r'(?i)\bnot\b', ' not ', e)
    e = e.replace('<>', '!=').replace('=', '==').replace('<==', '<=').replace('>==', '>=').replace('!==', '!=')
    try:
        return bool(eval(e, {'__builtins__': {}}, {'True': True, 'False': False}))
    except Exception:
        return True


def apply_conditionals(toks, defines, opts, path, rep):
    """Return the active token stream for the given define set."""
    out = []
    stack = []  # entries: [parent_active, this_branch_taken, any_taken, line]
    active = True
    defines = set(defines)
    for t in toks:
        if t.kind == 'dir':
            body = t.text[2:-1].strip()
            m = re.match(r'([A-Za-z]+)\s*(.*)', body, re.S)
            if not m:
                continue
            d = m.group(1).upper()
            arg = m.group(2).strip()
            if d in ('IFDEF', 'IFNDEF', 'IF', 'IFOPT'):
                if d == 'IFDEF':
                    v = arg.split()[0].upper() in defines if arg else False
                elif d == 'IFNDEF':
                    v = arg.split()[0].upper() not in defines if arg else True
                elif d == 'IFOPT':
                    v = opts.get(arg.strip()[:2].upper(), False)
                else:
                    v = eval_if(arg, defines)
                stack.append([active, v, v, t.line])
                active = active and v
            elif d in ('ELSE',):
                if not stack:
                    rep.add('ERROR', 'C', path, t.line, '{$ELSE} without {$IF...}')
                    continue
                fr = stack[-1]
                v = not fr[2]
                fr[1] = v
                fr[2] = fr[2] or v
                active = fr[0] and v
            elif d == 'ELSEIF':
                if not stack:
                    rep.add('ERROR', 'C', path, t.line, '{$ELSEIF} without {$IF}')
                    continue
                fr = stack[-1]
                v = (not fr[2]) and eval_if(arg, defines)
                fr[1] = v
                fr[2] = fr[2] or v
                active = fr[0] and v
            elif d in ('ENDIF', 'IFEND'):
                if not stack:
                    rep.add('ERROR', 'C', path, t.line, '{$%s} without {$IF...}' % d)
                    continue
                fr = stack.pop()
                active = fr[0]
            elif active and d == 'DEFINE':
                defines.add(arg.split()[0].upper())
            elif active and d == 'UNDEF':
                defines.discard(arg.split()[0].upper())
            elif active and len(d) == 1 and arg[:1] in '+-':
                opts[d] = arg[:1] == '+'
            elif active and d in ('RANGECHECKS', 'OVERFLOWCHECKS'):
                opts['R' if d == 'RANGECHECKS' else 'Q'] = arg.upper().startswith('ON')
            elif active and d == 'I' and arg and arg[0] not in '+-':
                rep.add('WARN', 'C', path, t.line, 'include file %s not followed by checker' % arg)
            continue
        if active:
            out.append(t)
    for fr in stack:
        rep.add('ERROR', 'C', path, fr[3], 'unterminated conditional directive')
    return out


# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------

def skip_parens(toks, i):
    """toks[i] is '(' or '[' or '<'; return index after matching close."""
    open_ = toks[i].text
    close = {'(': ')', '[': ']', '<': '>'}[open_]
    depth = 0
    j = i
    while j < len(toks):
        tx = toks[j].text
        if tx == open_:
            depth += 1
        elif tx == close:
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    return j


def norm_type(tokens):
    s = ''.join(t.text if t.kind != 'kw' else ' ' + t.low + ' ' for t in tokens)
    s = re.sub(r'\s+', ' ', s).strip().lower()
    # strip unit qualifiers for comparison: System.SysUtils.TBytes -> tbytes
    s = re.sub(r'\b(?:[a-z_][a-z0-9_]*\.)+(?=[a-z_][a-z0-9_]*\b)', '', s)
    return s


def parse_params(toks, i):
    """toks[i] == '('.  Returns (list of (modifier, type_norm, has_default), next_index)."""
    end = skip_parens(toks, i)
    inner = toks[i + 1:end - 1]
    groups = []
    cur = []
    depth = 0
    for t in inner:
        if t.text in ('(', '[', '<'):
            depth += 1
        elif t.text in (')', ']', '>'):
            depth -= 1
        if t.text == ';' and depth == 0:
            groups.append(cur)
            cur = []
        else:
            cur.append(t)
    if cur:
        groups.append(cur)
    params = []
    for g in groups:
        if not g:
            continue
        mod = ''
        k = 0
        if g[0].low in ('const', 'var', 'out'):
            mod = g[0].low
            k = 1
            if k < len(g) and g[k].text == '[':  # [ref]
                k = skip_parens(g, k)
        elif g[0].text == '[':
            k = skip_parens(g, 0)
            if k < len(g) and g[k].low in ('const', 'var', 'out'):
                mod = g[k].low
                k += 1
        names = []
        while k < len(g) and g[k].text != ':':
            if g[k].kind in ('id', 'kw') and g[k].text != ',':
                names.append(g[k].text)
            k += 1
        typ = ''
        dflt = False
        if k < len(g) and g[k].text == ':':
            rest = g[k + 1:]
            eq = [x for x, t in enumerate(rest) if t.text == '=']
            if eq:
                dflt = True
                rest = rest[:eq[0]]
            typ = norm_type(rest)
        for _ in names or ['?']:
            params.append((mod, typ, dflt))
    return params, end


class Routine:
    def __init__(self):
        self.kind = ''        # procedure/function/constructor/destructor/operator
        self.cls = ''         # owning class (lower) for methods
        self.name = ''
        self.params = []
        self.params_given = True
        self.result = ''
        self.is_class = False
        self.directives = set()
        self.line = 0

    def sig(self):
        return (tuple((m, t) for m, t, _ in self.params), self.result, self.is_class)


def parse_routine_header(toks, i, owner_prefix=True):
    """toks[i] is procedure/function/constructor/destructor/operator, possibly preceded by
    'class' (caller handles).  Returns (Routine, index after header incl. directives)."""
    r = Routine()
    r.kind = toks[i].low
    r.line = toks[i].line
    j = i + 1
    # name (possibly qualified, possibly generic)
    parts = []
    while j < len(toks):
        t = toks[j]
        if t.kind in ('id', 'kw') and t.text not in ('(', ':', ';'):
            parts.append(t.text)
            j += 1
            if j < len(toks) and toks[j].text == '<':
                # generic params on name
                j = skip_parens(toks, j)
            if j < len(toks) and toks[j].text == '.':
                j += 1
                continue
        break
    if parts:
        r.name = parts[-1]
        r.cls = '.'.join(parts[:-1])
    if j < len(toks) and toks[j].text == '(':
        r.params, j = parse_params(toks, j)
    else:
        r.params_given = False
    if j < len(toks) and toks[j].text == ':':
        k = j + 1
        res = []
        depth = 0
        while k < len(toks) and not (toks[k].text == ';' and depth == 0):
            if toks[k].text in ('<', '(', '['):
                depth += 1
            elif toks[k].text in ('>', ')', ']'):
                depth -= 1
            res.append(toks[k])
            k += 1
        r.result = norm_type(res)
        j = k
    if j < len(toks) and toks[j].text == ';':
        j += 1
    # directives
    while j < len(toks):
        t = toks[j]
        if t.low in DIRECTIVE_WORDS and t.low not in ('private', 'protected', 'public', 'published',
                                                       'strict', 'read', 'write', 'default',
                                                       'index', 'name', 'stored', 'implements',
                                                       'nodefault', 'readonly', 'writeonly'):
            r.directives.add(t.low)
            j += 1
            # directive arguments (message WM_X; deprecated 'x'; external 'dll' name 'x')
            while j < len(toks) and toks[j].text != ';':
                if toks[j].low in ('name', 'index', 'delayed'):
                    r.directives.add(toks[j].low)
                j += 1
            if j < len(toks) and toks[j].text == ';':
                j += 1
            continue
        if t.low == 'inline':
            r.directives.add('inline')
            j += 1
            if j < len(toks) and toks[j].text == ';':
                j += 1
            continue
        break
    return r, j


# ---------------------------------------------------------------------------
# main per-file analysis
# ---------------------------------------------------------------------------

RTL_IDENT_UNITS = {
    'tinterlocked': 'System.SyncObjs', 'tevent': 'System.SyncObjs',
    'tcriticalsection': 'System.SyncObjs', 'tsimpleevent': 'System.SyncObjs',
    'tmutex': 'System.SyncObjs', 'tsemaphore': 'System.SyncObjs',
    'tlightweightevent': 'System.SyncObjs', 'tlightweightsemaphore': 'System.SyncObjs',
    'tspinwait': 'System.SyncObjs', 'infinite': 'Winapi.Windows|System.SyncObjs', 'tspinlock': 'System.SyncObjs', 'twaitresult': 'System.SyncObjs',
    'wrsignaled': 'System.SyncObjs', 'wrtimeout': 'System.SyncObjs',
    'tobjectlist': 'System.Generics.Collections', 'tdictionary': 'System.Generics.Collections',
    'tobjectdictionary': 'System.Generics.Collections', 'tqueue': 'System.Generics.Collections',
    'tthreadedqueue': 'System.Generics.Collections', 'tstack': 'System.Generics.Collections',
    'tpair': 'System.Generics.Collections', 'tthreadlist': 'System.Classes',
    'tcomparer': 'System.Generics.Defaults', 'tequalitycomparer': 'System.Generics.Defaults',
    'tnetencoding': 'System.NetEncoding',
    'tdirectory': 'System.IOUtils', 'tpath': 'System.IOUtils', 'tfile': 'System.IOUtils',
    'tstopwatch': 'System.Diagnostics',
    'tjsonobject': 'System.JSON', 'tjsonvalue': 'System.JSON', 'tjsonarray': 'System.JSON',
    'tjsonstring': 'System.JSON', 'tjsonnumber': 'System.JSON', 'tjsonbool': 'System.JSON',
    'tjsontrue': 'System.JSON', 'tjsonfalse': 'System.JSON', 'tjsonnull': 'System.JSON',
    'tjsonpair': 'System.JSON',
    'tthread': 'System.Classes', 'tstringlist': 'System.Classes', 'tstream': 'System.Classes',
    'tmemorystream': 'System.Classes', 'tstringstream': 'System.Classes',
    'tbytesstream': 'System.Classes', 'tfilestream': 'System.Classes', 'thandlestream': 'System.Classes',
    'tstrings': 'System.Classes', 'tcomponent': 'System.Classes', 'tnotifyevent': 'System.Classes',
    'tstreamreader': 'System.Classes', 'tstreamwriter': 'System.Classes', 'tlist': 'System.Classes|System.Generics.Collections',
    'exception': 'System.SysUtils', 'format': 'System.SysUtils', 'inttostr': 'System.SysUtils',
    'strtoint': 'System.SysUtils', 'strtointdef': 'System.SysUtils', 'trystrtoint': 'System.SysUtils',
    'freeandnil': 'System.SysUtils', 'tencoding': 'System.SysUtils', 'tstringbuilder': 'System.SysUtils',
    'fileexists': 'System.SysUtils', 'directoryexists': 'System.SysUtils',
    'extractfilepath': 'System.SysUtils', 'extractfilename': 'System.SysUtils',
    'includetrailingpathdelimiter': 'System.SysUtils', 'getenvironmentvariable': 'System.SysUtils',
    'now': 'System.SysUtils', 'formatdatetime': 'System.SysUtils', 'sametext': 'System.SysUtils',
    'uppercase': 'System.SysUtils', 'lowercase': 'System.SysUtils', 'trim': 'System.SysUtils',
    'eaccessviolation': 'System.SysUtils', 'eoutofmemory': 'System.SysUtils',
    'einvalidpointer': 'System.SysUtils', 'eabort': 'System.SysUtils', 'eargumentexception': 'System.SysUtils',
    'econverterror': 'System.SysUtils', 'eoserror': 'System.SysUtils', 'raiselastoserror': 'System.SysUtils',
    'syserrormessage': 'System.SysUtils', 'sleep': 'System.SysUtils|Winapi.Windows',
    'createguid': 'System.SysUtils', 'guidtostring': 'System.SysUtils', 'tformatsettings': 'System.SysUtils',
    'exceptobject': 'System', 'tbytes': 'System.SysUtils|System', 'emptystr': 'System.SysUtils',
    'getlasterror': 'Winapi.Windows|System.SysUtils', 'tprocedure': 'System.SysUtils',
    'tfunc': 'System.SysUtils', 'tproc': 'System.SysUtils', 'tpredicate': 'System.SysUtils',
    'ttimespan': 'System.TimeSpan',
    'waitforsingleobject': 'Winapi.Windows', 'closehandle': 'Winapi.Windows',
    'createprocess': 'Winapi.Windows', 'createpipe': 'Winapi.Windows', 'readfile': 'Winapi.Windows',
    'writefile': 'Winapi.Windows', 'peeknamedpipe': 'Winapi.Windows', 'terminateprocess': 'Winapi.Windows',
    'getexitcodeprocess': 'Winapi.Windows', 'tsecurityattributes': 'Winapi.Windows',
    'tstartupinfo': 'Winapi.Windows', 'tprocessinformation': 'Winapi.Windows',
    'getstdhandle': 'Winapi.Windows', 'std_error_handle': 'Winapi.Windows',
    'std_output_handle': 'Winapi.Windows', 'std_input_handle': 'Winapi.Windows',
    'invalid_handle_value': 'Winapi.Windows',
    'wait_object_0': 'Winapi.Windows', 'wait_timeout': 'Winapi.Windows', 'gettickcount': 'Winapi.Windows',
    'gettickcount64': 'Winapi.Windows', 'setconsoleoutputcp': 'Winapi.Windows', 'cp_utf8': 'Winapi.Windows',
    'sethandleinformation': 'Winapi.Windows', 'handle_flag_inherit': 'Winapi.Windows',
    'createjobobject': 'Winapi.Windows', 'assignprocesstojobobject': 'Winapi.Windows',
    'outputdebugstring': 'Winapi.Windows', 'cancelioex': 'Winapi.Windows', 'cancelsynchronousio': 'Winapi.Windows',
    'dword': 'Winapi.Windows|System', 'thandle': 'System|Winapi.Windows',
    'trtticontext': 'System.Rtti', 'tvalue': 'System.Rtti',
    'tregex': 'System.RegularExpressions', 'ttask': 'System.Threading', 'itask': 'System.Threading',
    'tparallel': 'System.Threading',
    'millisecondsbetween': 'System.DateUtils', 'secondsbetween': 'System.DateUtils',
    'incmillisecond': 'System.DateUtils', 'incsecond': 'System.DateUtils', 'datetoiso8601': 'System.DateUtils',
    'iso8601todate': 'System.DateUtils', 'ttimezone': 'System.DateUtils', 'dateutils': 'System.DateUtils',
    'startstext': 'System.StrUtils', 'startsstr': 'System.StrUtils', 'endstext': 'System.StrUtils',
    'endsstr': 'System.StrUtils', 'containstext': 'System.StrUtils', 'containsstr': 'System.StrUtils',
    'replacestr': 'System.StrUtils', 'replacetext': 'System.StrUtils', 'posex': 'System.StrUtils',
    'splitstring': 'System.StrUtils', 'dupestring': 'System.StrUtils', 'leftstr': 'System.StrUtils',
    'rightstr': 'System.StrUtils', 'midstr': 'System.StrUtils', 'ansicontainstext': 'System.StrUtils',
    'matchstr': 'System.StrUtils', 'matchtext': 'System.StrUtils', 'indexstr': 'System.StrUtils',
    'indextext': 'System.StrUtils', 'reversestring': 'System.StrUtils',
    'ifthen': 'System.StrUtils|System.Math', 'max': 'System.Math', 'min': 'System.Math',
    'ensurerange': 'System.Math', 'inrange': 'System.Math', 'ceil': 'System.Math', 'floor': 'System.Math',
    'tcharacter': 'System.Character', 'iswhitespace': 'System.Character',
}

STD_UNITS_PREFIX = ('System', 'Winapi', 'Vcl', 'Data', 'Xml', 'Web', 'Soap', 'FireDAC', 'IdHTTP', 'SHDocVw')


class FileInfo:
    def __init__(self, path):
        self.path = path
        self.kind = ''
        self.name = ''
        self.uses = []      # (unit, line, section)
        self.classes = {}   # lower qualified name -> dict
        self.decl_routines = []  # interface-section standalone routines
        self.impl_routines = []  # implementation routines (methods and plain)
        self.idents = defaultdict(list)


def analyze(path, toks, rep, search_dirs, all_unit_files):
    fi = FileInfo(path)
    base = os.path.basename(path)
    stem, ext = os.path.splitext(base)
    if not toks:
        rep.add('ERROR', 'S', path, 1, 'empty file')
        return fi
    t0 = toks[0]
    if t0.low not in ('unit', 'program', 'library', 'package'):
        rep.add('ERROR', 'S', path, t0.line, 'file does not start with unit/program/library')
    else:
        fi.kind = t0.low
        j = 1
        parts = []
        while j < len(toks) and toks[j].text != ';' and toks[j].text != '(':
            if toks[j].text != '.':
                parts.append(toks[j].text)
            j += 1
        fi.name = '.'.join(parts)
        if fi.name.lower() != stem.lower():
            rep.add('ERROR', 'S', path, t0.line,
                    '%s name %r does not match file name %r (E2141/F1026 style)' % (fi.kind, fi.name, stem))
        elif fi.name != stem:
            rep.add('WARN', 'S', path, t0.line, 'name case differs from file name: %r vs %r' % (fi.name, stem))

    # ---- uses clauses
    section = 'interface' if fi.kind == 'unit' else 'program'
    i = 0
    used_all = {}
    while i < len(toks):
        t = toks[i]
        if t.low == 'implementation' and t.kind == 'kw':
            section = 'implementation'
        if t.low == 'uses' and t.kind == 'kw':
            j = i + 1
            expect_name = True
            while j < len(toks):
                u = toks[j]
                if expect_name:
                    if u.kind not in ('id', 'kw') or u.low in ('begin', 'type', 'var', 'const'):
                        rep.add('ERROR', 'U', path, u.line, 'uses: expected unit name, got %r' % u.text)
                        break
                    name = [u.text]
                    j += 1
                    while j + 1 < len(toks) and toks[j].text == '.' and toks[j + 1].kind in ('id', 'kw'):
                        name.append(toks[j + 1].text)
                        j += 2
                    uname = '.'.join(name)
                    inpath = None
                    if j < len(toks) and toks[j].low == 'in':
                        if j + 1 < len(toks) and toks[j + 1].kind == 'str':
                            inpath = toks[j + 1].text.strip("'")
                            j += 2
                        else:
                            rep.add('ERROR', 'U', path, u.line, "uses: 'in' without file path")
                            j += 1
                    if uname.lower() in used_all:
                        rep.add('ERROR', 'U', path, u.line,
                                'unit %s listed twice in uses (E2004 identifier redeclared; first line %d)'
                                % (uname, used_all[uname.lower()]))
                    used_all[uname.lower()] = u.line
                    fi.uses.append((uname, u.line, section))
                    if inpath:
                        p = os.path.normpath(os.path.join(os.path.dirname(path), inpath.replace('\\', '/')))
                        if not os.path.exists(p):
                            rep.add('ERROR', 'U', path, u.line, "uses %s in '%s': file not found" % (uname, inpath))
                        else:
                            ustem = os.path.splitext(os.path.basename(p))[0]
                            if ustem.lower() != uname.lower():
                                rep.add('ERROR', 'U', path, u.line,
                                        "uses %s in '%s': file stem differs from unit name" % (uname, inpath))
                    else:
                        if not uname.startswith(STD_UNITS_PREFIX) and uname.lower() not in all_unit_files:
                            rep.add('ERROR', 'U', path, u.line,
                                    'uses %s: unit not found in search path %s and not an RTL namespace'
                                    % (uname, ','.join(search_dirs)))
                    expect_name = False
                    continue
                else:
                    if u.text == ',':
                        expect_name = True
                        j += 1
                        continue
                    if u.text == ';':
                        break
                    rep.add('ERROR', 'U', path, u.line, "uses: expected ',' or ';', got %r" % u.text)
                    break
            i = j
        i += 1

    block_check(path, toks, rep, fi)
    collect_decls(path, toks, rep, fi)
    check_methods(path, rep, fi)
    check_rtl_idents(path, toks, rep, fi)
    return fi


# ---------------------------------------------------------------------------
# block pairing, class member order, inline var
# ---------------------------------------------------------------------------

def prev_sig(toks, i):
    return toks[i - 1] if i > 0 else None


def block_check(path, toks, rep, fi):
    stack = []   # dicts: kind, line, extra
    n = len(toks)
    unit_end_seen = False
    in_impl = False
    # state for top-level decl parsing: are we inside a routine body?  approximate via stack
    i = 0
    member_start = False
    pdepth = 0
    while i < n:
        t = toks[i]
        lw = t.low
        top = stack[-1] if stack else None
        if t.text in ('(', '['):
            pdepth += 1
        elif t.text in (')', ']'):
            pdepth -= 1

        # --- member order inside class/record bodies
        if top and top['kind'] in ('class', 'record', 'object') and member_start:
            member_start = False
            if lw in ('private', 'protected', 'public', 'published', 'automated'):
                top['state'] = 'fields'
                member_start = True
                i += 1
                continue
            if lw == 'strict':
                top['state'] = 'fields'
                member_start = True
                i += 2
                continue
            if lw == 'var' or (lw == 'class' and i + 1 < n and toks[i + 1].low == 'var') or lw == 'threadvar':
                top['state'] = 'fields'
                member_start = True
                i += 2 if lw == 'class' else 1
                continue
            if lw in ('const', 'type', 'resourcestring') or (lw == 'class' and i + 1 < n and toks[i + 1].low == 'const'):
                top['state'] = 'consttype'
                member_start = True
                i += 2 if lw == 'class' else 1
                continue
            if lw in ('procedure', 'function', 'constructor', 'destructor', 'property', 'operator') or \
               (lw == 'class' and i + 1 < n and toks[i + 1].low in ('procedure', 'function', 'constructor',
                                                                     'destructor', 'property', 'operator')):
                top['state'] = 'methods'
                # skip to end of header (the ';' at paren depth 0); directives come as member starts
                j = i
                depth = 0
                while j < n:
                    if toks[j].text in ('(', '['):
                        depth += 1
                    elif toks[j].text in (')', ']'):
                        depth -= 1
                    elif toks[j].text == ';' and depth == 0:
                        break
                    j += 1
                i = j + 1
                member_start = True
                continue
            if lw == 'case' and top['kind'] == 'record':
                top['variant'] = True
                # skip until 'of'
                while i < n and toks[i].low != 'of':
                    i += 1
                i += 1
                member_start = True
                continue
            if t.kind == 'id' and i + 1 < n and toks[i + 1].text in (':', ','):
                if top.get('state') == 'methods':
                    rep.add('ERROR', 'F', path, t.line,
                            "E2169 field '%s' declared after a method/property in the same section of %s '%s' "
                            "(add 'var' or a visibility keyword before it, or move it up)"
                            % (t.text, top['kind'], top.get('name', '?')))
                elif top.get('state') == 'consttype' and top['kind'] != 'record':
                    rep.add('WARN', 'F', path, t.line,
                            "field-like '%s' after nested const/type section in '%s' (needs 'var')"
                            % (t.text, top.get('name', '?')))
            # not a recognised member start: fall through to normal processing

        if t.kind == 'kw' or t.kind == 'id':
            if lw == 'implementation' and t.kind == 'kw':
                in_impl = True
            if lw == 'begin':
                stack.append({'kind': 'begin', 'line': t.line})
            elif lw == 'asm':
                stack.append({'kind': 'asm', 'line': t.line})
            elif lw == 'try':
                stack.append({'kind': 'try', 'line': t.line, 'handlers': 0})
            elif lw == 'repeat':
                stack.append({'kind': 'repeat', 'line': t.line})
            elif lw == 'until':
                if not top or top['kind'] != 'repeat':
                    rep.add('ERROR', 'B', path, t.line, "'until' without matching 'repeat' (open: %s)" % _desc(top))
                else:
                    stack.pop()
            elif lw == 'case':
                if top and top['kind'] == 'record' and t.kind == 'kw':
                    top['variant'] = True
                else:
                    stack.append({'kind': 'case', 'line': t.line})
            elif lw in ('finally', 'except'):
                if not top or top['kind'] != 'try':
                    rep.add('ERROR', 'B', path, t.line, "'%s' without matching 'try' (open: %s)" % (lw, _desc(top)))
                else:
                    top['handlers'] += 1
                    if top['handlers'] > 1:
                        rep.add('ERROR', 'B', path, t.line,
                                "second '%s' in the same try (opened line %d)" % (lw, top['line']))
            elif lw == 'record' and t.kind == 'kw':
                nm = _type_name_before(toks, i)
                stack.append({'kind': 'record', 'line': t.line, 'state': 'fields', 'name': nm})
                member_start = True
                # record helper for X
                if i + 1 < n and toks[i + 1].low == 'helper':
                    i += 3
                    continue
            elif lw in ('class', 'object', 'interface', 'dispinterface') and t.kind in ('kw', 'id'):
                pv = prev_sig(toks, i)
                is_type_def = pv is not None and (pv.text == '=' or pv.low in ('packed',))
                if lw == 'interface' and not is_type_def:
                    pass  # unit section keyword
                elif lw == 'object' and pv is not None and pv.low == 'of':
                    pass  # procedure of object
                elif is_type_def:
                    j = i + 1
                    if j < n and toks[j].low == 'of':
                        pass  # metaclass
                    else:
                        while j < n and toks[j].low in ('sealed', 'abstract'):
                            j += 1
                        if j < n and toks[j].low == 'helper':
                            j += 2  # helper for
                            while j < n and toks[j].text not in (';',) and toks[j].kind in ('id', 'kw', 'sym') and \
                                    toks[j].text != '(' and not _is_member_start(toks[j]):
                                if toks[j].text == '<':
                                    j = skip_parens(toks, j)
                                    continue
                                j += 1
                        if j < n and toks[j].text == '(':
                            j = skip_parens(toks, j)
                        if j < n and toks[j].text == '[':   # interface GUID
                            pass
                        if j < n and toks[j].text == ';':
                            pass  # forward decl or short form class(Exception);
                        else:
                            nm = _type_name_before(toks, i)
                            stack.append({'kind': 'class' if lw != 'interface' and lw != 'dispinterface' else 'intf',
                                          'line': t.line, 'state': 'fields', 'name': nm})
                            member_start = True
                            i = j
                            continue
            elif lw == 'end':
                if not stack:
                    if i + 1 < n and toks[i + 1].text == '.':
                        unit_end_seen = True
                        break
                    rep.add('ERROR', 'B', path, t.line, "'end' without matching block opener")
                else:
                    fr = stack.pop()
                    if fr['kind'] == 'try' and fr['handlers'] == 0:
                        rep.add('ERROR', 'B', path, fr['line'], "'try' (line %d) closed by 'end' at line %d without finally/except"
                                % (fr['line'], t.line))
                    if fr['kind'] == 'repeat':
                        rep.add('ERROR', 'B', path, t.line, "'end' closes 'repeat' opened at line %d" % fr['line'])
                    if fr['kind'] == 'unitinit':
                        if i + 1 < n and toks[i + 1].text == '.':
                            unit_end_seen = True
                            break
                    if not stack and fi.kind in ('program', 'library') and i + 1 < n and toks[i + 1].text == '.':
                        unit_end_seen = True
                        break
            elif lw in ('initialization',) and t.kind == 'kw':
                if stack:
                    rep.add('ERROR', 'B', path, t.line, "'initialization' with open blocks: %s" % _desc(stack[-1]))
                    stack.clear()
                stack.append({'kind': 'unitinit', 'line': t.line})
            elif lw == 'finalization' and t.kind == 'kw':
                if not top or top['kind'] != 'unitinit':
                    rep.add('ERROR', 'B', path, t.line, "'finalization' with open blocks: %s" % _desc(top))
            elif lw in ('var', 'const') and t.kind == 'kw' and top and top['kind'] in ('begin', 'try', 'case', 'repeat', 'unitinit'):
                # inline declaration?  'for var', or statement position
                pv = prev_sig(toks, i)
                if pdepth == 0 and pv is not None and (pv.text == ';' or pv.low in ('begin', 'try', 'finally', 'except', 'do',
                                                                   'then', 'else', 'repeat', 'for')):
                    rep.add('WARN', 'V', path, t.line,
                            "inline '%s' declaration (Delphi 10.3+; project rule prefers classic var sections)" % lw)
            elif lw in ('procedure', 'function', 'constructor', 'destructor', 'implementation', 'type') and \
                    t.kind == 'kw' and stack and stack[-1]['kind'] in ('begin', 'try', 'case', 'repeat') and \
                    lw in ('implementation',):
                rep.add('ERROR', 'B', path, t.line, "'%s' reached with open block %s" % (lw, _desc(stack[-1])))
                stack.clear()
        if t.text == ';' and top and top['kind'] in ('class', 'record', 'object', 'intf'):
            member_start = True
        i += 1

    if not unit_end_seen:
        rep.add('ERROR', 'S', path, toks[-1].line, "no final 'end.' found (unbalanced blocks?)")
    for fr in stack:
        if fr['kind'] != 'unitinit':
            rep.add('ERROR', 'B', path, fr['line'], "unclosed '%s' opened at line %d" % (fr['kind'], fr['line']))
    if fi.kind == 'unit':
        lows = [(t.low, t.kind, t.line) for t in toks]
        has_intf = any(l == 'interface' and k == 'kw' and _is_section(toks, idx) for idx, (l, k, _) in enumerate(lows))
        has_impl = any(l == 'implementation' and k == 'kw' for l, k, _ in lows)
        if not has_intf or not has_impl:
            rep.add('ERROR', 'S', path, 1, 'unit lacks interface or implementation section')


def _is_section(toks, idx):
    pv = toks[idx - 1] if idx > 0 else None
    return pv is not None and pv.text == ';'


def _is_member_start(t):
    return t.low in ('private', 'protected', 'public', 'published', 'strict', 'procedure', 'function',
                     'property', 'constructor', 'destructor', 'class', 'var', 'const', 'type')


def _type_name_before(toks, i):
    j = i - 1
    while j >= 0 and toks[j].text != '=':
        j -= 1
    if j > 0:
        k = j - 1
        if toks[k].text == '>':
            depth = 0
            while k >= 0:
                if toks[k].text == '>':
                    depth += 1
                elif toks[k].text == '<':
                    depth -= 1
                    if depth == 0:
                        k -= 1
                        break
                k -= 1
        return toks[k].text if k >= 0 else '?'
    return '?'


def _desc(fr):
    if not fr:
        return 'none'
    return "%s@%d" % (fr['kind'], fr['line'])


# ---------------------------------------------------------------------------
# declarations: classes, methods, routines
# ---------------------------------------------------------------------------

def collect_decls(path, toks, rep, fi):
    n = len(toks)
    section = 'interface' if fi.kind == 'unit' else 'implementation'
    i = 0
    # Pass over top-level declarations.  We track depth via begin/end in bodies by a mini block parser.
    type_section = False
    pdepth = 0
    while i < n:
        t = toks[i]
        lw = t.low
        if t.text in ('(', '['):
            pdepth += 1
            i += 1
            continue
        if t.text in (')', ']'):
            pdepth -= 1
            i += 1
            continue
        if pdepth > 0:
            i += 1
            continue
        if lw == 'implementation' and t.kind == 'kw':
            section = 'implementation'
            i += 1
            continue
        if lw == 'type' and t.kind == 'kw':
            type_section = True
            i += 1
            continue
        if lw in ('var', 'const', 'resourcestring', 'threadvar', 'begin', 'initialization', 'uses') and t.kind == 'kw':
            type_section = False
        # type declarations of classes/records/interfaces at this level
        if type_section and t.kind in ('id',) and i + 1 < n and (toks[i + 1].text in ('=', '<')):
            j = i + 1
            gen = ''
            if toks[j].text == '<':
                j2 = skip_parens(toks, j)
                gen = ''.join(x.text for x in toks[j:j2])
                j = j2
            if j < n and toks[j].text == '=':
                k = j + 1
                if k < n and toks[k].low == 'packed':
                    k += 1
                if k < n and toks[k].low in ('class', 'record', 'object', 'interface', 'dispinterface'):
                    kind = toks[k].low
                    if kind in ('class', 'interface', 'dispinterface') and k + 1 < n and toks[k + 1].text == ';':
                        i = k + 2
                        continue
                    if kind == 'class' and k + 1 < n and toks[k + 1].low == 'of':
                        i = k + 2
                        continue
                    end_i = parse_type_body(path, toks, k, rep, fi, t.text, section, prefix='')
                    i = end_i
                    continue
        if lw in ('procedure', 'function', 'constructor', 'destructor', 'operator') and t.kind in ('kw', 'id'):
            is_class = i > 0 and toks[i - 1].low == 'class'
            pv = toks[i - 1] if i > 0 else None
            # skip procedural type declarations: "= procedure", "reference to procedure", ": procedure"
            if pv is not None and (pv.text in ('=', ':', ',', '(') or pv.low in ('to', 'of')):
                i += 1
                continue
            r, j = parse_routine_header(toks, i)
            r.is_class = is_class
            if section == 'interface' and fi.kind == 'unit':
                fi.decl_routines.append(r)
                i = j
                continue
            # implementation: forward / external have no body
            if 'forward' in r.directives or 'external' in r.directives:
                if not r.cls:
                    fi.decl_routines.append(r)
                i = j
                continue
            fi.impl_routines.append(r)
            # skip body: local decls then begin..end
            i = skip_routine_body(toks, j, fi, section)
            continue
        i += 1


def skip_routine_body(toks, j, fi, section):
    n = len(toks)
    # local declarations may contain nested routines and type decls; find the 'begin' or 'asm' at depth 0
    while j < n:
        t = toks[j]
        if t.low in ('procedure', 'function') and t.kind == 'kw':
            pv = toks[j - 1]
            if pv.text in ('=', ':', ',', '(') or pv.low in ('to', 'of'):
                j += 1
                continue
            r, k = parse_routine_header(toks, j)
            j = skip_routine_body(toks, k, fi, section)
            continue
        if t.low in ('record', 'class', 'object', 'interface') and t.kind in ('kw',) and toks[j - 1].text == '=':
            if toks[j + 1].text == ';' or toks[j + 1].low == 'of':
                j += 1
                continue
            j = _skip_block(toks, j)
            continue
        if t.low in ('begin', 'asm'):
            return _skip_block(toks, j)
        j += 1
    return j


def _skip_block(toks, j):
    """toks[j] opens a block (begin/asm/record/class/...). Return index after matching end."""
    depth = 0
    n = len(toks)
    rec_stack = []
    while j < n:
        t = toks[j]
        lw = t.low
        if t.kind == 'kw' or t.kind == 'id':
            if lw in ('begin', 'try', 'asm') and t.kind == 'kw':
                depth += 1
                rec_stack.append(lw)
            elif lw == 'case' and t.kind == 'kw':
                if rec_stack and rec_stack[-1] == 'record':
                    pass
                else:
                    depth += 1
                    rec_stack.append('case')
            elif lw == 'record' and t.kind == 'kw':
                depth += 1
                rec_stack.append('record')
            elif lw in ('class', 'object', 'interface') and t.kind == 'kw' and toks[j - 1].text in ('=',) \
                    and toks[j + 1].text != ';' and toks[j + 1].low != 'of':
                k = j + 1
                if toks[k].text == '(':
                    k = skip_parens(toks, k)
                if toks[k].text != ';':
                    depth += 1
                    rec_stack.append('class')
            elif lw == 'end':
                depth -= 1
                if rec_stack:
                    rec_stack.pop()
                if depth == 0:
                    j += 1
                    if j < n and toks[j].text == ';':
                        j += 1
                    return j
        j += 1
    return j


def parse_type_body(path, toks, k, rep, fi, name, section, prefix):
    """toks[k] is class/record/object/interface.  Collect members.  Return index after 'end;'."""
    n = len(toks)
    kind = toks[k].low
    qname = (prefix + '.' if prefix else '') + name
    info = {'name': qname, 'kind': kind, 'ancestor': None, 'methods': defaultdict(list),
            'members': set(), 'line': toks[k].line, 'section': section, 'properties': []}
    j = k + 1
    while j < n and toks[j].low in ('sealed', 'abstract'):
        j += 1
    if j < n and toks[j].low == 'helper':
        j += 1
        if toks[j].low == 'for':
            j += 2
            info['ancestor'] = '<helper>'
    if j < n and toks[j].text == '(':
        e = skip_parens(toks, j)
        anc = [x.text for x in toks[j + 1:e - 1]]
        info['ancestor'] = ''.join(anc).split(',')[0] if anc else None
        j = e
    if j < n and toks[j].text == '[':
        j = skip_parens(toks, j)
    if j < n and toks[j].text == ';':
        # short form class(Exception);
        fi.classes[qname.lower()] = info
        return j + 1
    fi.classes[qname.lower()] = info
    in_variant = False
    while j < n:
        t = toks[j]
        lw = t.low
        if lw == 'end':
            j += 1
            if j < n and toks[j].text == ';':
                j += 1
            break
        if lw in ('private', 'protected', 'public', 'published', 'strict', 'var', 'automated'):
            j += 1
            continue
        if lw == 'case' and kind == 'record':
            in_variant = True
            while j < n and toks[j].low != 'of':
                if toks[j].kind == 'id' and toks[j + 1].text == ':':
                    info['members'].add(toks[j].low)
                j += 1
            j += 1
            continue
        if lw == 'type':
            j += 1
            # nested types until a member keyword
            while j < n:
                if toks[j].kind == 'id' and j + 1 < n and toks[j + 1].text in ('=', '<'):
                    nm = toks[j].text
                    q = j + 1
                    if toks[q].text == '<':
                        q = skip_parens(toks, q)
                    if toks[q].text != '=':
                        break
                    q += 1
                    if toks[q].low == 'packed':
                        q += 1
                    if toks[q].low in ('class', 'record', 'object', 'interface') and toks[q + 1].text != ';' \
                            and toks[q + 1].low != 'of':
                        info['members'].add(nm.lower())
                        j = parse_type_body(path, toks, q, rep, fi, nm, section, qname)
                        continue
                    # other nested type: skip to ';' at depth 0 (handle procedure types with parens)
                    info['members'].add(nm.lower())
                    d = 0
                    while j < n:
                        if toks[j].text in ('(', '['):
                            d += 1
                        elif toks[j].text in (')', ']'):
                            d -= 1
                        elif toks[j].text == ';' and d == 0:
                            break
                        j += 1
                    j += 1
                    continue
                break
            continue
        if lw == 'const' or (lw == 'class' and toks[j + 1].low == 'const'):
            j += 1 if lw == 'const' else 2
            while j < n and toks[j].kind == 'id' and toks[j + 1].text in ('=', ':'):
                info['members'].add(toks[j].low)
                while j < n and toks[j].text != ';':
                    j += 1
                j += 1
            continue
        if lw == 'class' and toks[j + 1].low == 'var':
            j += 2
            continue
        is_cls = False
        if lw == 'class' and toks[j + 1].low in ('procedure', 'function', 'constructor', 'destructor',
                                                   'property', 'operator'):
            is_cls = True
            j += 1
            t = toks[j]
            lw = t.low
        if lw in ('procedure', 'function', 'constructor', 'destructor', 'operator'):
            r, e = parse_routine_header(toks, j)
            r.is_class = is_cls
            r.cls = qname
            info['methods'][r.name.lower()].append(r)
            info['members'].add(r.name.lower())
            j = e
            continue
        if lw == 'property':
            pn = toks[j + 1].text
            info['members'].add(pn.lower())
            e = j
            d = 0
            acc = {}
            while e < n:
                if toks[e].text in ('(', '['):
                    d += 1
                elif toks[e].text in (')', ']'):
                    d -= 1
                elif toks[e].text == ';' and d == 0:
                    break
                if d == 0 and toks[e].low in ('read', 'write') and e + 1 < n and toks[e + 1].kind == 'id':
                    acc[toks[e].low] = (toks[e + 1].text, toks[e + 1].line)
                e += 1
            e += 1
            if e < n and toks[e].low == 'default' and toks[e + 1].text == ';':
                e += 2
            info['properties'].append((pn, acc, toks[j].line))
            j = e
            continue
        if t.kind == 'id' and j + 1 < n and toks[j + 1].text in (':', ','):
            # field list
            while j < n and toks[j].text != ':':
                if toks[j].kind == 'id':
                    info['members'].add(toks[j].low)
                j += 1
            d = 0
            while j < n:
                if toks[j].text in ('(', '[', '<'):
                    d += 1
                elif toks[j].text in (')', ']', '>'):
                    d -= 1
                elif toks[j].text == ';' and d <= 0:
                    break
                elif toks[j].low == 'record' and toks[j].kind == 'kw':
                    j = _skip_block(toks, j) - 1
                    break
                elif toks[j].low == 'end' and in_variant:
                    break
                j += 1
            if toks[j].text == ';':
                j += 1
            continue
        if t.text == '(' and in_variant:
            j = skip_parens(toks, j)
            continue
        j += 1
    return j


def _find_class(fi, cls):
    c = cls.lower()
    c = re.sub(r'<[^>]*>', '', c)
    if c in fi.classes:
        return fi.classes[c]
    # strip generic params in declared names
    for k, v in fi.classes.items():
        if re.sub(r'<[^>]*>', '', k) == c:
            return v
    return None


def check_methods(path, rep, fi):
    impl_by_cls = defaultdict(list)
    plain_impl = defaultdict(list)
    for r in fi.impl_routines:
        if r.cls:
            impl_by_cls[re.sub(r'<[^>]*>', '', r.cls.lower())].append(r)
        else:
            plain_impl[r.name.lower()].append(r)
    # implemented methods must be declared
    for cls, rs in impl_by_cls.items():
        info = _find_class(fi, cls)
        if info is None:
            for r in rs:
                rep.add('ERROR', 'M', path, r.line, "implementation of %s.%s but class '%s' not declared in this unit"
                        % (r.cls, r.name, r.cls))
            continue
        for r in rs:
            decls = info['methods'].get(r.name.lower())
            if not decls:
                rep.add('ERROR', 'M', path, r.line, "E2003/E2037: %s.%s implemented but not declared in class"
                        % (r.cls, r.name))
                continue
            if not r.params_given and len(decls) == 1 and not r.result:
                continue
            match = [d for d in decls if _sig_eq(d, r)]
            if not match:
                if len(decls) == 1 and not r.params_given:
                    # omitted param list allowed when not overloaded, but result type must be omitted or same
                    if r.result and r.result != decls[0].result:
                        rep.add('ERROR', 'M', path, r.line, '%s.%s result type differs from declaration' % (r.cls, r.name))
                    continue
                rep.add('ERROR', 'M', path, r.line,
                        "E2037: %s.%s implementation signature %s does not match declaration(s) %s"
                        % (r.cls, r.name, _sig_str(r), ' | '.join(_sig_str(d) + '@%d' % d.line for d in decls)))
    # declared methods must be implemented
    for cname, info in fi.classes.items():
        if info['kind'] in ('interface', 'dispinterface'):
            continue
        for mname, decls in info['methods'].items():
            if len(decls) > 1:
                for d in decls:
                    if 'overload' not in d.directives:
                        rep.add('ERROR', 'M', path, d.line, "E2252/E2004: overloaded %s.%s lacks 'overload' directive"
                                % (info['name'], d.name))
            for d in decls:
                if 'abstract' in d.directives or 'external' in d.directives:
                    continue
                impls = [r for r in impl_by_cls.get(re.sub(r'<[^>]*>', '', cname), []) if r.name.lower() == mname]
                if not impls:
                    rep.add('ERROR', 'M', path, d.line, "E2065: unsatisfied forward or external declaration %s.%s"
                            % (info['name'], d.name))
                    continue
                if len(decls) > 1 and not any(_sig_eq(d, r) for r in impls):
                    rep.add('ERROR', 'M', path, d.line, "E2065: no implementation matches overload %s.%s%s"
                            % (info['name'], d.name, _sig_str(d)))
        # property accessors
        chain_known = True
        members = set(info['members'])
        anc = info['ancestor']
        seen = set()
        while anc and anc.lower() not in seen:
            seen.add(anc.lower())
            ai = _find_class(fi, anc)
            if ai is None:
                if anc.lower() not in ('tobject', 'tinterfacedobject'):
                    chain_known = False
                break
            members |= ai['members']
            anc = ai['ancestor']
        if info['kind'] == 'class' and info['ancestor'] is None:
            pass
        for pn, acc, line in info['properties']:
            for k, (nm, l2) in acc.items():
                if nm.lower() not in members and chain_known:
                    rep.add('ERROR', 'P', path, l2, "property %s.%s %s accessor '%s' not found in class (E2168/E2003)"
                            % (info['name'], pn, k, nm))
    # interface routines implemented
    for d in fi.decl_routines:
        if 'external' in d.directives:
            continue
        impls = plain_impl.get(d.name.lower())
        if not impls:
            rep.add('ERROR', 'R', path, d.line, "E2065: routine %s declared but not implemented" % d.name)
            continue
        if not any((not r.params_given) or _sig_eq(d, r) for r in impls):
            rep.add('ERROR', 'R', path, d.line, "E2037: routine %s%s: implementation signature differs (%s)"
                    % (d.name, _sig_str(d), ' | '.join(_sig_str(r) for r in impls)))


def _sig_eq(a, b):
    if len(a.params) != len(b.params):
        return False
    for (m1, t1, _), (m2, t2, _) in zip(a.params, b.params):
        if m1 != m2:
            return False
        if t1 != t2:
            return False
    if a.kind in ('function',) and b.result and a.result != b.result:
        return False
    if a.is_class != b.is_class:
        return False
    return True


def _sig_str(r):
    return '(%s)%s%s' % ('; '.join(('%s ' % m if m else '') + t for m, t, _ in r.params),
                         (': ' + r.result) if r.result else '', ' [class]' if r.is_class else '')


# ---------------------------------------------------------------------------
# RTL identifier -> unit heuristic
# ---------------------------------------------------------------------------

def check_rtl_idents(path, toks, rep, fi):
    used = {u.lower() for u, _, _ in fi.uses}
    used.add('system')
    declared = set()
    for k, v in fi.classes.items():
        declared.add(k.split('.')[-1])
    flagged = set()
    for idx, t in enumerate(toks):
        if t.kind != 'id':
            continue
        lw = t.low
        if lw not in RTL_IDENT_UNITS or lw in declared:
            continue
        pv = toks[idx - 1] if idx else None
        if pv is not None and pv.text == '.':
            continue  # member access like X.Format
        nx = toks[idx + 1] if idx + 1 < len(toks) else None
        if nx is not None and nx.text == ':' and pv is not None and pv.text in (';', '(', 'var', 'const'):
            continue  # parameter / field named like a RTL ident
        units = RTL_IDENT_UNITS[lw].split('|')
        if lw == 'tlist' and nx is not None and nx.text == '<':
            units = ['System.Generics.Collections']
        if lw in ('max', 'min') and (nx is None or nx.text != '('):
            continue
        if not any(u.lower() in used for u in units):
            key = (lw, units[0])
            if key in flagged:
                continue
            flagged.add(key)
            rep.add('ERROR' if lw not in ('sleep', 'tbytes', 'dword', 'thandle', 'getlasterror', 'max', 'min', 'ifthen', 'format', 'trim') else 'WARN',
                    'I', path, t.line,
                    "identifier '%s' normally comes from %s, which is not in this unit's uses (E2003 undeclared identifier?)"
                    % (t.text, ' or '.join(units)))


# ---------------------------------------------------------------------------

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--define', action='append', default=[])
    ap.add_argument('--search', action='append', default=[])
    ap.add_argument('--root', default='.')
    ap.add_argument('paths', nargs='+')
    a = ap.parse_args()
    defines = {d.upper() for d in a.define} | {'MSWINDOWS', 'UNICODE', 'CONDITIONALEXPRESSIONS'}
    files = []
    for p in a.paths:
        if os.path.isdir(p):
            for dp, _, fs in os.walk(p):
                for f in fs:
                    if f.lower().endswith(('.pas', '.dpr')):
                        files.append(os.path.join(dp, f))
        else:
            files.append(p)
    files.sort()
    search = a.search or ['ACP', 'Tests', '.']
    all_units = set()
    for sd in search:
        d = os.path.join(a.root, sd)
        if os.path.isdir(d):
            for f in os.listdir(d):
                if f.lower().endswith('.pas'):
                    all_units.add(os.path.splitext(f)[0].lower())
    rep = Report()
    for f in files:
        with open(f, encoding='utf-8-sig', errors='replace') as fh:
            src = fh.read()
        raw = tokenize(src, f, rep)
        toks = apply_conditionals(raw, defines, {'R': False, 'Q': False}, f, rep)
        analyze(f, toks, rep, search, all_units)
    errs = [x for x in rep.items if x[0] == 'ERROR']
    warns = [x for x in rep.items if x[0] == 'WARN']
    for sev, code, p, line, msg in sorted(rep.items, key=lambda x: (x[2], x[3])):
        print('%s %s:%d [%s] %s' % (sev, os.path.relpath(p, a.root), line, code, msg))
    print('--- %d files, %d errors, %d warnings (defines: %s)' % (len(files), len(errs), len(warns),
                                                                  ','.join(sorted(defines))))
    return 1 if errs else 0


if __name__ == '__main__':
    sys.exit(main())
