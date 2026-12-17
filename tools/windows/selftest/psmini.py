"""psmini - executes a small subset of PowerShell, for check_kit.py.

The kit's pure decision functions in AcpValidation.psm1 (Get-AcpRunPlan,
Get-AcpRunnerArguments, Get-AcpFastMMAttribution, ConvertTo-AcpSafeTextWith,
Get-AcpVerdict) are written in this subset so that their real source text can
be executed on a machine without PowerShell. Anything outside the subset
raises Unsupported, so a construct the interpreter does not understand makes
the self-check fail instead of being skipped.

Semantics follow Windows PowerShell 5.1 where the subset needs them:
case-insensitive -eq/-contains on strings, output streams that unroll arrays
(a function returning a one-element array yields the element; @() collects),
$null-safe member access, foreach over $null doing nothing, typed parameters
defaulting to '' / 0 / $false.

This is a test aid, not a PowerShell implementation. It does not prove that
real PowerShell behaves the same way; selftest/Test-AcpKitLogic.ps1 runs the
same cases in real PowerShell on Windows.
"""
import re


class Unsupported(Exception):
    pass


class PSRuntimeError(Exception):
    pass


# ---------------------------------------------------------------------------
# values
# ---------------------------------------------------------------------------

class PSObj:
    """PSCustomObject / hashtable / JSON object: ordered, case-insensitive keys."""

    def __init__(self, items=None):
        self._d = {}
        self._names = {}
        for k, v in (items or {}).items():
            self[k] = v

    def __getitem__(self, k):
        return self._d.get(k.lower())

    def __setitem__(self, k, v):
        lk = k.lower()
        if lk not in self._names:
            self._names[lk] = k
        self._d[lk] = v

    def has(self, k):
        return k.lower() in self._d

    def keys(self):
        return [self._names[k] for k in self._d]

    def __repr__(self):
        return 'PSObj(%r)' % {self._names[k]: v for k, v in self._d.items()}


class Void:
    """Result of a void method call: emits nothing."""


VOID = Void()


class MatchObj:
    def __init__(self, m):
        self.m = m


def from_json(v):
    if isinstance(v, dict):
        return PSObj({k: from_json(x) for k, x in v.items()})
    if isinstance(v, list):
        return [from_json(x) for x in v]
    return v


def truthy(v):
    if v is None or v is VOID:
        return False
    if isinstance(v, bool):
        return v
    if isinstance(v, (int, float)):
        return v != 0
    if isinstance(v, str):
        return v != ''
    if isinstance(v, list):
        if len(v) == 0:
            return False
        if len(v) == 1:
            return truthy(v[0])
        return True
    return True


def to_str(v):
    if v is None or v is VOID:
        return ''
    if isinstance(v, bool):
        return 'True' if v else 'False'
    if isinstance(v, list):
        return ' '.join(to_str(x) for x in v)
    if isinstance(v, (int, float, str)):
        return str(v)
    raise Unsupported('string conversion of %r' % (v,))


def to_int(v):
    if v is None:
        return 0
    if isinstance(v, bool):
        return int(v)
    if isinstance(v, int):
        return v
    if isinstance(v, str):
        try:
            return int(v.strip())
        except ValueError:
            raise PSRuntimeError('cannot convert %r to int' % v)
    raise Unsupported('int conversion of %r' % (v,))


def collapse(items):
    if len(items) == 0:
        return None
    if len(items) == 1:
        return items[0]
    return list(items)


def emit(out, v):
    if v is VOID:
        return
    if isinstance(v, list):
        out.extend(v)
    else:
        out.append(v)


def ps_eq(a, b):
    if isinstance(a, list):
        raise Unsupported('-eq with a collection on the left')
    if a is None or b is None:
        return a is None and b is None
    if isinstance(a, bool):
        return a == truthy(b)
    if isinstance(a, int):
        if isinstance(b, str):
            try:
                return a == int(b.strip())
            except ValueError:
                return False
        if isinstance(b, (int, bool)):
            return a == int(b)
        return False
    if isinstance(a, str):
        return a.lower() == to_str(b).lower()
    return a is b


def ps_cmp(a, b):
    if a is None and b is None:
        return 0
    if a is None:
        return -1
    if b is None:
        return 1
    if isinstance(a, str):
        x, y = a.lower(), to_str(b).lower()
    else:
        x, y = to_int(a), to_int(b)
    return (x > y) - (x < y)


def ps_add(a, b):
    if a is None:
        return b if not isinstance(b, list) else list(b)
    if isinstance(a, list):
        return a + (b if isinstance(b, list) else [b])
    if isinstance(a, str):
        return a + to_str(b)
    if isinstance(a, bool):
        raise Unsupported('+ on a boolean')
    if isinstance(a, int):
        return a + to_int(b)
    raise Unsupported('+ on %r' % (a,))


def as_list(v):
    if v is None:
        return []
    if isinstance(v, list):
        return v
    return [v]


def net_regex(p):
    # .NET and Python agree on the constructs the kit uses; reject the ones
    # that differ instead of guessing.
    if '(?<' in p and not p.startswith('(?<=') and '(?<=' not in p and '(?<!' not in p:
        raise Unsupported('named groups in regex %r' % p)
    return p


def cast(tname, v):
    t = tname.lower()
    if t in ('bool', 'boolean', 'switch'):
        return truthy(v)
    if t in ('int', 'int32', 'int64', 'long'):
        return to_int(v)
    if t == 'string':
        return to_str(v)
    if t == 'string[]':
        return [to_str(x) for x in as_list(v)]
    if t in ('object', 'psobject'):
        return v
    if t == 'void':
        return VOID
    raise Unsupported('cast to [%s]' % tname)


# ---------------------------------------------------------------------------
# tokenizer
# ---------------------------------------------------------------------------

KEYWORDS = {'if', 'elseif', 'else', 'foreach', 'in', 'return', 'continue', 'break', 'param', 'function'}


class Tok:
    __slots__ = ('kind', 'val', 'space', 'line')

    def __init__(self, kind, val, space, line):
        self.kind, self.val, self.space, self.line = kind, val, space, line

    def __repr__(self):
        return '%s(%r)@%d' % (self.kind, self.val, self.line)


VALUE_END = {'VAR', 'STR', 'NUM', 'RPAREN', 'RBRACK', 'MEMBER'}


def tokenize(text):
    toks = []
    i, n, line = 0, len(text), 1
    space = True

    def add(kind, val):
        nonlocal space
        toks.append(Tok(kind, val, space, line))
        space = False

    while i < n:
        c = text[i]
        if c in ' \t\r':
            i += 1
            space = True
            continue
        if c == '\n':
            add('NL', None)
            line += 1
            i += 1
            space = True
            continue
        if text.startswith('<#', i):
            j = text.find('#>', i)
            j = n if j < 0 else j + 2
            line += text.count('\n', i, j)
            i = j
            space = True
            continue
        if c == '#':
            j = text.find('\n', i)
            i = n if j < 0 else j
            space = True
            continue
        if c == '`':
            raise Unsupported('backtick at line %d' % line)
        if c == "'":
            j, buf = i + 1, []
            while True:
                if j >= n:
                    raise PSRuntimeError('unterminated string at line %d' % line)
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        buf.append("'")
                        j += 2
                        continue
                    break
                buf.append(text[j])
                j += 1
            add('STR', ''.join(buf))
            line += text.count('\n', i, j)
            i = j + 1
            continue
        if c == '"':
            j = text.find('"', i + 1)
            body = text[i + 1:j]
            if j < 0 or '$' in body or '`' in body:
                raise Unsupported('double-quoted string with expansion at line %d' % line)
            add('STR', body)
            i = j + 1
            continue
        if c == '$':
            m = re.compile(r'\$((?:script:|env:)?[A-Za-z_][\w]*)').match(text, i)
            if not m:
                raise Unsupported('variable syntax at line %d' % line)
            add('VAR', m.group(1))
            i = m.end()
            continue
        if c == '@' and text.startswith('@(', i):
            add('ATPAREN', None)
            i += 2
            continue
        if c == '@' and text.startswith('@{', i):
            add('ATBRACE', None)
            i += 2
            continue
        if c == '[':
            prev = toks[-1] if toks else None
            if prev is not None and prev.kind in VALUE_END and not space:
                add('LBRACK', None)
                i += 1
                continue
            depth, j = 0, i
            while j < n:
                if text[j] == '[':
                    depth += 1
                elif text[j] == ']':
                    depth -= 1
                    if depth == 0:
                        break
                j += 1
            add('TYPE', text[i + 1:j])
            i = j + 1
            continue
        if c == ']':
            add('RBRACK', None)
            i += 1
            continue
        if text.startswith('::', i):
            add('DCOLON', None)
            i += 2
            continue
        if text.startswith('++', i):
            add('INC', None)
            i += 2
            continue
        if text.startswith('+=', i):
            add('PLUSEQ', None)
            i += 2
            continue
        if c == '-' and i + 1 < n and text[i + 1].isalpha():
            m = re.compile(r'-([A-Za-z]+)').match(text, i)
            add('DASH', m.group(1))
            i = m.end()
            continue
        if c.isdigit():
            m = re.compile(r'\d+').match(text, i)
            add('NUM', int(m.group(0)))
            i = m.end()
            continue
        if c.isalpha() or c == '_':
            m = re.compile(r'[A-Za-z_][\w\-.]*').match(text, i)
            word = m.group(0)
            prev = toks[-1] if toks else None
            if prev is not None and prev.kind == 'DOT' and not space:
                m = re.compile(r'[A-Za-z_]\w*').match(text, i)
                add('MEMBER', m.group(0))
                i = m.end()
                continue
            i = m.end()
            if word.lower() == 'new-object':
                add('WORD', word)
                while i < n and text[i] in ' \t':
                    i += 1
                depth, j = 0, i
                while j < n and (depth > 0 or text[j] not in ' \t\r\n)'):
                    if text[j] == '[':
                        depth += 1
                    elif text[j] == ']':
                        depth -= 1
                    j += 1
                add('TYPENAME', text[i:j])
                i = j
                continue
            add('WORD', word)
            continue
        simple = {'{': 'LBRACE', '}': 'RBRACE', '(': 'LPAREN', ')': 'RPAREN', ',': 'COMMA', ';': 'SEMI',
                  '=': 'ASSIGN', '+': 'PLUS', '!': 'BANG', '.': 'DOT', '|': 'PIPE'}
        if c in simple:
            add(simple[c], None)
            i += 1
            continue
        raise Unsupported('character %r at line %d' % (c, line))
    add('EOF', None)
    return toks


# ---------------------------------------------------------------------------
# parser -> nested tuples
# ---------------------------------------------------------------------------

class Parser:
    def __init__(self, toks):
        self.t = toks
        self.i = 0
        self.nl_skip = 0

    def peek(self, k=0):
        j = self.i
        seen = 0
        while True:
            tok = self.t[j]
            if tok.kind == 'NL' and self.nl_skip:
                j += 1
                continue
            if seen == k:
                return tok
            seen += 1
            j += 1

    def next(self):
        while self.t[self.i].kind == 'NL' and self.nl_skip:
            self.i += 1
        tok = self.t[self.i]
        self.i += 1
        return tok

    def expect(self, kind, val=None):
        tok = self.next()
        if tok.kind != kind or (val is not None and (tok.val or '').lower() != val):
            raise Unsupported('expected %s %s, got %r' % (kind, val or '', tok))
        return tok

    def skip_seps(self):
        while self.t[self.i].kind in ('NL', 'SEMI'):
            self.i += 1

    def at_word(self, w):
        tok = self.peek()
        return tok.kind == 'WORD' and tok.val.lower() == w

    # -- statements --
    def block(self):
        self.expect('LBRACE')
        saved, self.nl_skip = self.nl_skip, 0
        stmts = self.statements('RBRACE')
        self.nl_skip = saved
        self.expect('RBRACE')
        return stmts

    def statements(self, end):
        out = []
        while True:
            self.skip_seps()
            if self.t[self.i].kind == end:
                return out
            out.append(self.statement())
            tok = self.t[self.i]
            if tok.kind not in ('NL', 'SEMI', end):
                raise Unsupported('unexpected %r after a statement' % tok)

    def statement(self):
        tok = self.peek()
        if tok.kind == 'WORD':
            w = tok.val.lower()
            if w == 'if':
                self.next()
                branches = []
                self.expect('LPAREN')
                cond = self.paren_pipeline()
                branches.append((cond, self.block()))
                other = None
                while True:
                    j = self.i
                    while self.t[j].kind == 'NL':
                        j += 1
                    nxt = self.t[j]
                    if nxt.kind == 'WORD' and nxt.val.lower() == 'elseif':
                        self.i = j + 1
                        self.expect('LPAREN')
                        cond = self.paren_pipeline()
                        branches.append((cond, self.block()))
                    elif nxt.kind == 'WORD' and nxt.val.lower() == 'else':
                        self.i = j + 1
                        other = self.block()
                        break
                    else:
                        break
                return ('if', branches, other)
            if w == 'foreach':
                self.next()
                self.expect('LPAREN')
                var = self.expect('VAR').val
                self.expect('WORD', 'in')
                coll = self.paren_pipeline()
                return ('foreach', var, coll, self.block())
            if w == 'return':
                self.next()
                if self.t[self.i].kind in ('NL', 'SEMI', 'RBRACE', 'EOF'):
                    return ('return', None)
                return ('return', self.pipeline())
            if w in ('continue', 'break'):
                self.next()
                return (w,)
            if w in ('for', 'while', 'do', 'switch', 'try', 'trap', 'throw', 'function', 'param'):
                raise Unsupported('statement %r at line %d' % (w, tok.line))
        # assignment?
        if tok.kind == 'VAR':
            save = self.i
            target = self.postfix()
            nxt = self.peek()
            if nxt.kind in ('ASSIGN', 'PLUSEQ'):
                self.next()
                value = self.pipeline()
                return ('assign', target, nxt.kind, value)
            if nxt.kind == 'INC':
                self.next()
                return ('inc', target)
            self.i = save
        return ('expr', self.pipeline())

    def paren_pipeline(self):
        saved, self.nl_skip = self.nl_skip, 1
        p = self.pipeline()
        self.nl_skip = saved
        self.expect('RPAREN')
        return p

    def pipeline(self):
        tok = self.peek()
        if tok.kind == 'WORD' and tok.val.lower() not in KEYWORDS:
            node = self.command()
        else:
            node = self.expr_list()
        if self.peek().kind == 'PIPE':
            raise Unsupported('pipeline at line %d' % self.peek().line)
        return node

    def command(self):
        name = self.next().val
        if name.lower() == 'new-object':
            tn = self.expect('TYPENAME').val
            return ('new', tn)
        args = []
        while True:
            tok = self.peek()
            if tok.kind in ('NL', 'SEMI', 'RPAREN', 'RBRACE', 'EOF', 'PIPE'):
                break
            if tok.kind == 'DASH':
                self.next()
                nxt = self.peek()
                if nxt.kind in ('NL', 'SEMI', 'RPAREN', 'RBRACE', 'EOF', 'DASH'):
                    args.append(('named', tok.val, ('const', True)))
                else:
                    args.append(('named', tok.val, self.unary()))
                continue
            args.append(('pos', self.unary()))
        return ('call', name, args)

    def expr_list(self):
        first = self.expression()
        if self.peek().kind != 'COMMA':
            return first
        items = [first]
        while self.peek().kind == 'COMMA':
            self.next()
            items.append(self.expression())
        return ('array', items)

    def expression(self):
        left = self.comparison()
        while True:
            tok = self.peek()
            if tok.kind == 'DASH' and tok.val.lower() in ('and', 'or'):
                self.next()
                right = self.comparison()
                left = (tok.val.lower(), left, right)
            else:
                return left

    CMP = {'eq', 'ne', 'gt', 'ge', 'lt', 'le', 'contains', 'notcontains', 'ceq', 'cne', 'ieq', 'ine'}

    def comparison(self):
        left = self.additive()
        while True:
            tok = self.peek()
            if tok.kind == 'DASH' and tok.val.lower() in self.CMP:
                self.next()
                left = ('cmp', tok.val.lower(), left, self.additive())
            elif tok.kind == 'DASH' and tok.val.lower() not in ('and', 'or'):
                raise Unsupported('operator -%s at line %d' % (tok.val, tok.line))
            else:
                return left

    def additive(self):
        left = self.unary()
        while self.peek().kind == 'PLUS':
            self.next()
            left = ('add', left, self.unary())
        return left

    def unary(self):
        tok = self.peek()
        if tok.kind == 'DASH' and tok.val.lower() == 'not':
            self.next()
            return ('not', self.unary())
        if tok.kind == 'BANG':
            self.next()
            return ('not', self.unary())
        if tok.kind == 'TYPE':
            nxt = self.peek(1)
            if nxt.kind in ('DCOLON', 'ATBRACE'):
                return self.postfix()
            self.next()
            return ('cast', tok.val, self.unary())
        return self.postfix()

    def postfix(self):
        node = self.primary()
        while True:
            tok = self.t[self.i]
            if tok.kind == 'DOT' and not tok.space:
                self.i += 1
                mem = self.t[self.i]
                if mem.kind != 'MEMBER':
                    raise Unsupported('member access at line %d' % tok.line)
                self.i += 1
                if self.t[self.i].kind == 'LPAREN' and not self.t[self.i].space:
                    self.i += 1
                    node = ('mcall', node, mem.val, self.call_args())
                else:
                    node = ('member', node, mem.val)
            elif tok.kind == 'LBRACK':
                self.i += 1
                saved, self.nl_skip = self.nl_skip, 1
                idx = self.expression()
                self.nl_skip = saved
                self.expect('RBRACK')
                node = ('index', node, idx)
            else:
                return node

    def call_args(self):
        saved, self.nl_skip = self.nl_skip, 1
        args = []
        if self.peek().kind != 'RPAREN':
            args.append(self.expression())
            while self.peek().kind == 'COMMA':
                self.next()
                args.append(self.expression())
        self.expect('RPAREN')
        self.nl_skip = saved
        return args

    def primary(self):
        tok = self.next()
        k = tok.kind
        if k == 'VAR':
            return ('var', tok.val)
        if k == 'STR':
            return ('const', tok.val)
        if k == 'NUM':
            return ('const', tok.val)
        if k == 'LPAREN':
            return ('paren', self.paren_pipeline())
        if k == 'ATPAREN':
            saved, self.nl_skip = self.nl_skip, 0
            stmts = self.statements('RPAREN')
            self.nl_skip = saved
            self.expect('RPAREN')
            return ('subarray', stmts)
        if k == 'ATBRACE':
            return ('hash', self.hash_body())
        if k == 'TYPE':
            nxt = self.next()
            if nxt.kind == 'ATBRACE':
                if tok.val.lower() not in ('pscustomobject', 'ordered'):
                    raise Unsupported('[%s]@{}' % tok.val)
                return ('hash', self.hash_body())
            if nxt.kind == 'DCOLON':
                mem = self.next()
                if mem.kind != 'WORD':
                    raise Unsupported('static member at line %d' % tok.line)
                if self.t[self.i].kind == 'LPAREN' and not self.t[self.i].space:
                    self.i += 1
                    return ('scall', tok.val, mem.val, self.call_args())
                return ('sprop', tok.val, mem.val)
            raise Unsupported('type literal at line %d' % tok.line)
        raise Unsupported('unexpected %r' % tok)

    def hash_body(self):
        saved, self.nl_skip = self.nl_skip, 0
        entries = []
        while True:
            self.skip_seps()
            tok = self.next()
            if tok.kind == 'RBRACE':
                break
            if tok.kind not in ('WORD', 'STR'):
                raise Unsupported('hashtable key %r' % tok)
            self.expect('ASSIGN')
            entries.append((tok.val, self.pipeline()))
        self.nl_skip = saved
        return entries


# ---------------------------------------------------------------------------
# functions in a module file
# ---------------------------------------------------------------------------

class Function:
    def __init__(self, name, params, body):
        self.name, self.params, self.body = name, params, body


def match_brace(text, start):
    """Index of the brace that closes the one at text[start]; skips strings,
    here-strings and comments."""
    i, n, depth = start, len(text), 0
    while i < n:
        c = text[i]
        if text.startswith('<#', i):
            j = text.find('#>', i + 2)
            i = n if j < 0 else j + 2
            continue
        if c == '#':
            j = text.find('\n', i)
            i = n if j < 0 else j
            continue
        if text.startswith("@'", i) or text.startswith('@"', i):
            q = text[i + 1]
            m = re.compile(r'\n' + q + '@').search(text, i + 2)
            i = n if not m else m.end()
            continue
        if c == "'":
            j = i + 1
            while j < n:
                if text[j] == "'":
                    if j + 1 < n and text[j + 1] == "'":
                        j += 2
                        continue
                    break
                j += 1
            i = j + 1
            continue
        if c == '"':
            j = i + 1
            while j < n and text[j] != '"':
                j += 2 if text[j] == '`' else 1
            i = j + 1
            continue
        if c == '{':
            depth += 1
        elif c == '}':
            depth -= 1
            if depth == 0:
                return i
        i += 1
    raise PSRuntimeError('unbalanced braces')


def extract_function_source(text, name):
    m = re.search(r'(?im)^function\s+' + re.escape(name) + r'\s*\{', text)
    if not m:
        raise PSRuntimeError('function %s not found' % name)
    start = m.end() - 1
    return text[start:match_brace(text, start) + 1]


def parse_function(text, name):
    src = extract_function_source(text, name)
    p = Parser(tokenize(src))
    p.expect('LBRACE')
    p.skip_seps()
    params = []
    if p.at_word('param'):
        p.next()
        p.expect('LPAREN')
        p.nl_skip = 1
        while p.peek().kind != 'RPAREN':
            types = []
            while p.peek().kind == 'TYPE':
                types.append(p.next().val)
            var = p.expect('VAR').val
            default = None
            if p.peek().kind == 'ASSIGN':
                p.next()
                default = p.expression()
            simple = [t for t in types if '(' not in t]
            params.append((var, simple[-1] if simple else None, default))
            if p.peek().kind == 'COMMA':
                p.next()
        p.next()
        p.nl_skip = 0
    body = p.statements('RBRACE')
    return Function(name, params, body)


def module_script_vars(text):
    vars_ = {}
    for m in re.finditer(r"(?m)^\$script:(\w+)\s*=\s*(.+)$", text):
        expr = m.group(2).strip()
        try:
            node = Parser(tokenize(expr)).expr_list()
        except Unsupported:
            continue
        try:
            vars_[m.group(1).lower()] = Interp({}, {}).eval(node, {})
        except (Unsupported, PSRuntimeError):
            continue
    return vars_


# ---------------------------------------------------------------------------
# evaluation
# ---------------------------------------------------------------------------

class _Return(Exception):
    def __init__(self, items):
        self.items = items


class _Continue(Exception):
    pass


class _Break(Exception):
    pass


def builtin_get_acpprop(args):
    obj = args.get('object')
    name = to_str(args.get('name'))
    default = args.get('default')
    if obj is None:
        return default
    if isinstance(obj, PSObj):
        return obj[name] if obj.has(name) else default
    return default


class Interp:
    def __init__(self, functions, script_vars, env=None):
        self.functions = {k.lower(): v for k, v in functions.items()}
        self.script_vars = script_vars
        self.env = env or {}

    # -- calls --
    def call(self, name, pos=(), named=None):
        """Calls a function; returns its output items (a list)."""
        named = dict(named or {})
        lname = name.lower()
        if lname == 'get-acpprop':
            spec = [('object', None), ('name', 'string'), ('default', None)]
            bound = self.bind(spec, list(pos), named, defaults={'default': None})
            out = []
            emit(out, builtin_get_acpprop(bound))
            return out
        fn = self.functions.get(lname)
        if fn is None:
            raise Unsupported('command %s' % name)
        spec = [(p[0].lower(), p[1]) for p in fn.params]
        local = {}
        defaults = {}
        for pname, ptype, pdefault in fn.params:
            if pdefault is not None:
                defaults[pname.lower()] = self.eval(pdefault, local)
        bound = self.bind(spec, list(pos), named, defaults)
        local.update(bound)
        out = []
        try:
            self.run(fn.body, local, out)
        except _Return as r:
            out.extend(r.items)
        return out

    def bind(self, spec, pos, named, defaults):
        bound = {}
        names = [s[0] for s in spec]
        for k, v in named.items():
            hits = [n for n in names if n == k.lower()] or [n for n in names if n.startswith(k.lower())]
            if len(hits) != 1:
                raise PSRuntimeError('cannot bind parameter -%s' % k)
            bound[hits[0]] = v
        free = [s for s in spec if s[0] not in bound]
        if len(pos) > len(free):
            raise PSRuntimeError('too many positional arguments')
        for (n, _), v in zip(free, pos):
            bound[n] = v
        for n, t in spec:
            if n not in bound:
                if n in defaults:
                    bound[n] = defaults[n]
                elif t is not None and t.lower() in ('string', 'int', 'bool', 'switch'):
                    bound[n] = cast(t, None)
                else:
                    bound[n] = None
            elif t is not None:
                bound[n] = cast(t, bound[n])
        return bound

    # -- statements --
    def run(self, stmts, local, out):
        for s in stmts:
            self.stmt(s, local, out)

    def stmt(self, s, local, out):
        k = s[0]
        if k == 'expr':
            emit(out, self.eval_pipeline_value(s[1], local, for_output=True))
        elif k == 'assign':
            value = self.eval(s[3], local)
            if s[2] == 'PLUSEQ':
                value = ps_add(self.eval(s[1], local), value)
            self.store(s[1], value, local)
        elif k == 'inc':
            self.store(s[1], ps_add(self.eval(s[1], local) or 0, 1), local)
        elif k == 'if':
            for cond, body in s[1]:
                if truthy(self.eval(cond, local)):
                    self.run(body, local, out)
                    return
            if s[2] is not None:
                self.run(s[2], local, out)
        elif k == 'foreach':
            coll = self.eval(s[2], local)
            for item in as_list(coll):
                local[s[1].lower()] = item
                try:
                    self.run(s[3], local, out)
                except _Continue:
                    continue
                except _Break:
                    break
        elif k == 'return':
            items = list(out)
            if s[1] is not None:
                emit(items, self.eval_pipeline_value(s[1], local, for_output=True))
            raise _Return(items[len(out):])
        elif k == 'continue':
            raise _Continue()
        elif k == 'break':
            raise _Break()
        else:
            raise Unsupported('statement %s' % k)

    def store(self, target, value, local):
        if target[0] == 'var':
            name = target[1].lower()
            if name.startswith('script:'):
                self.script_vars[name[7:]] = value
            elif name in ('true', 'false', 'null'):
                raise PSRuntimeError('cannot assign to $%s' % name)
            else:
                local[name] = value
        elif target[0] == 'index':
            obj = self.eval(target[1], local)
            key = self.eval(target[2], local)
            if isinstance(obj, PSObj):
                obj[to_str(key)] = value
            elif isinstance(obj, list):
                obj[to_int(key)] = value
            else:
                raise Unsupported('index assignment')
        elif target[0] == 'member':
            obj = self.eval(target[1], local)
            if not isinstance(obj, PSObj):
                raise Unsupported('member assignment')
            obj[target[2]] = value
        else:
            raise Unsupported('assignment target %s' % target[0])

    # -- expressions --
    def eval_pipeline_value(self, node, local, for_output=False):
        if node[0] == 'call':
            items = self.call_node(node, local)
            return items  # a list of output items: emit() unrolls it
        if node[0] == 'new':
            v = self.eval(node, local)
            return [v] if for_output else v
        v = self.eval(node, local)
        if for_output and isinstance(v, list):
            return v
        return v

    def call_node(self, node, local):
        pos, named = [], {}
        for a in node[2]:
            if a[0] == 'named':
                named[a[1]] = self.eval(a[2], local)
            else:
                pos.append(self.eval(a[1], local))
        return self.call(node[1], pos, named)

    def eval(self, node, local):
        k = node[0]
        if k == 'const':
            return node[1]
        if k == 'var':
            name = node[1].lower()
            if name == 'true':
                return True
            if name == 'false':
                return False
            if name == 'null':
                return None
            if name.startswith('script:'):
                if name[7:] not in self.script_vars:
                    raise PSRuntimeError('unknown $%s' % node[1])
                return self.script_vars[name[7:]]
            if name.startswith('env:'):
                return self.env.get(name[4:])
            return local.get(name)
        if k == 'paren':
            inner = node[1]
            if inner[0] == 'call':
                return collapse(self.call_node(inner, local))
            return self.eval(inner, local)
        if k == 'call':
            return collapse(self.call_node(node, local))
        if k == 'subarray':
            out = []
            self.run(node[1], local, out)
            return out
        if k == 'array':
            return [self.eval(x, local) for x in node[1]]
        if k == 'hash':
            obj = PSObj()
            for key, val in node[1]:
                obj[key] = self.eval(val, local)
            return obj
        if k == 'new':
            if re.match(r'(?i)^System\.Collections\.Generic\.List\[(object|string)\]$', node[1]):
                return []
            raise Unsupported('New-Object %s' % node[1])
        if k == 'cast':
            return cast(node[1], self.eval(node[2], local))
        if k == 'not':
            return not truthy(self.eval(node[1], local))
        if k == 'and':
            return truthy(self.eval(node[1], local)) and truthy(self.eval(node[2], local))
        if k == 'or':
            return truthy(self.eval(node[1], local)) or truthy(self.eval(node[2], local))
        if k == 'add':
            return ps_add(self.eval(node[1], local), self.eval(node[2], local))
        if k == 'cmp':
            return self.compare(node[1], self.eval(node[2], local), self.eval(node[3], local))
        if k == 'member':
            return self.member(self.eval(node[1], local), node[2])
        if k == 'index':
            obj = self.eval(node[1], local)
            idx = self.eval(node[2], local)
            if isinstance(obj, list):
                i = to_int(idx)
                return obj[i] if -len(obj) <= i < len(obj) else None
            if isinstance(obj, PSObj):
                return obj[to_str(idx)]
            if isinstance(obj, tuple) and obj and obj[0] == 'groups':
                g = obj[1].group(to_int(idx)) if obj[1] else ''
                return PSObj({'Value': g if g is not None else ''})
            raise Unsupported('indexing %r' % (obj,))
        if k == 'mcall':
            obj = self.eval(node[1], local)
            args = [self.eval(a, local) for a in node[3]]
            return self.method(obj, node[2], args)
        if k == 'scall':
            args = [self.eval(a, local) for a in node[3]]
            return self.static(node[1], node[2], args)
        if k == 'sprop':
            raise Unsupported('static property [%s]::%s' % (node[1], node[2]))
        raise Unsupported('expression %s' % k)

    def compare(self, op, a, b):
        if op in ('eq', 'ieq'):
            return ps_eq(a, b)
        if op in ('ne', 'ine'):
            return not ps_eq(a, b)
        if op in ('ceq', 'cne'):
            same = to_str(a) == to_str(b) if isinstance(a, str) else ps_eq(a, b)
            return same if op == 'ceq' else not same
        if op in ('contains', 'notcontains'):
            hit = any(ps_eq(x, b) for x in as_list(a))
            return hit if op == 'contains' else not hit
        c = ps_cmp(a, b)
        return {'gt': c > 0, 'ge': c >= 0, 'lt': c < 0, 'le': c <= 0}[op]

    def member(self, obj, name):
        lname = name.lower()
        if obj is None:
            return 0 if lname in ('count', 'length') else None
        if isinstance(obj, PSObj):
            if obj.has(name):
                return obj[name]
            if lname == 'count':
                return 1
            return None
        if isinstance(obj, list):
            if lname in ('count', 'length'):
                return len(obj)
            return collapse([self.member(x, name) for x in obj if x is not None])
        if isinstance(obj, str):
            if lname == 'length':
                return len(obj)
            if lname == 'count':
                return 1
            raise Unsupported('string member %s' % name)
        if isinstance(obj, MatchObj):
            if lname == 'success':
                return obj.m is not None
            if lname == 'groups':
                return ('groups', obj.m)
            if lname == 'value':
                return obj.m.group(0) if obj.m else ''
        if isinstance(obj, (bool, int)) and lname == 'count':
            return 1
        raise Unsupported('member %s of %r' % (name, obj))

    def method(self, obj, name, args):
        lname = name.lower()
        if isinstance(obj, list):
            if lname == 'add' and len(args) == 1:
                obj.append(args[0])
                return VOID
            if lname == 'contains' and len(args) == 1:
                # List<T>.Contains: ordinal, case-sensitive
                return any(x == args[0] and type(x) is type(args[0]) for x in obj)
            if lname == 'toarray' and not args:
                return list(obj)
        if isinstance(obj, str):
            if lname == 'trim' and not args:
                return obj.strip(' \t\r\n')
            if lname == 'trimend' and len(args) == 1:
                return obj.rstrip(to_str(args[0]))
            if lname == 'tolowerinvariant' and not args:
                return obj.lower()
            if lname == 'toupperinvariant' and not args:
                return obj.upper()
            if lname == 'startswith' and len(args) == 1:
                return obj.startswith(to_str(args[0]))
            if lname == 'substring' and len(args) in (1, 2):
                st = to_int(args[0])
                if st > len(obj):
                    raise PSRuntimeError('Substring out of range')
                return obj[st:] if len(args) == 1 else obj[st:st + to_int(args[1])]
            if lname == 'replace' and len(args) == 2:
                return obj.replace(to_str(args[0]), to_str(args[1]))
            if lname == 'contains' and len(args) == 1:
                return to_str(args[0]) in obj
        if isinstance(obj, PSObj):
            if lname in ('containskey', 'contains') and len(args) == 1:
                return obj.has(to_str(args[0]))
        if obj is None:
            raise PSRuntimeError('You cannot call a method on a null-valued expression (%s)' % name)
        raise Unsupported('method %s on %r' % (name, obj))

    def static(self, tname, name, args):
        t, lname = tname.lower(), name.lower()
        if t in ('string', 'system.string'):
            if lname == 'join' and len(args) == 2:
                return to_str(args[0]).join(to_str(x) for x in as_list(args[1]))
            if lname == 'isnullorempty' and len(args) == 1:
                return args[0] is None or to_str(args[0]) == ''
        if t in ('regex', 'system.text.regularexpressions.regex'):
            if lname == 'match' and len(args) == 2:
                return MatchObj(re.search(net_regex(to_str(args[1])), to_str(args[0])))
            if lname == 'ismatch' and len(args) == 2:
                return re.search(net_regex(to_str(args[1])), to_str(args[0])) is not None
            if lname == 'escape' and len(args) == 1:
                return re.escape(to_str(args[0]))
            if lname == 'replace' and len(args) in (3, 4):
                flags = 0
                if len(args) == 4:
                    opt = to_str(args[3]).lower()
                    if opt != 'ignorecase':
                        raise Unsupported('regex option %s' % opt)
                    flags = re.IGNORECASE
                repl = to_str(args[2])
                if '$' in repl:
                    raise Unsupported('substitutions in a regex replacement')
                return re.sub(net_regex(to_str(args[1])), lambda m: repl, to_str(args[0]), flags=flags)
        raise Unsupported('[%s]::%s' % (tname, name))


def load_module(path, names, env=None):
    with open(path, encoding='utf-8-sig') as f:
        text = f.read()
    functions = {n: parse_function(text, n) for n in names}
    return Interp(functions, module_script_vars(text), env), text
