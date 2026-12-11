# Strict template renderer. Syntax and variables: docs/factory/prompt-templates.md.
# Inputs: --rawfile tpl <template>, --argjson vars <variables>, --arg file <name for messages>. Output: the text.
# Any error is raised as "<file>:<line>: <message>" and jq exits non-zero.
def lineat($s; $off): ($s[0:$off] | [match("\n"; "g")] | length) + 1;
def fail($line; $m): error("\($file):\($line): \($m)");

# Splits the template into text and tag tokens. `\{{` is a literal `{{`; a `{{` that never closes is an error.
def tokens($s):
  reduce ([$s | match("\\\\\\{\\{|\\{\\{[^}]*\\}\\}"; "g")][]) as $m ({pos: 0, out: []};
      .out += (if $m.offset > .pos then [{t: "text", v: $s[.pos:$m.offset], at: .pos}] else [] end)
    | .out += [if $m.string == "\\{{" then {t: "text", v: "{{", at: $m.offset}
               else {t: "tag", v: ($m.string[2:-2] | gsub("^\\s+|\\s+$"; "")), line: lineat($s; $m.offset)} end]
    | .pos = $m.offset + $m.length)
  | .out += (if .pos < ($s | length) then [{t: "text", v: $s[.pos:], at: .pos}] else [] end)
  | .out
  | map(if .t == "text" and (.v | contains("{{")) and .v != "{{"
        then fail(lineat($s; .at + (.v | index("{{"))); "unclosed {{")
        else . end);

def parse($toks):
  reduce $toks[] as $t ({stack: [{k: "root", items: []}]};
    if $t.t == "text" then .stack[-1].items += [{k: "text", v: $t.v}]
    else
      $t.v as $v
      | if ($v | test("^#each\\s+\\S")) then
          if any(.stack[]; .k == "each") then fail($t.line; "{{#each}} cannot be nested")
          else .stack += [{k: "each", arg: ($v | sub("^#each\\s+"; "")), line: $t.line, items: []}] end
        elif ($v | test("^#if\\s+\\S")) then
          .stack += [{k: "if", arg: ($v | sub("^#if\\s+"; "")), line: $t.line, items: []}]
        elif $v == "/each" or $v == "/if" then
          $v[1:] as $k
          | if .stack[-1].k != $k then fail($t.line; "unexpected {{\($v)}}")
            else .stack[-1] as $f | .stack |= .[:-1] | .stack[-1].items += [$f] end
        elif ($v | test("^[A-Za-z_][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)*$")) then
          .stack[-1].items += [{k: "var", arg: $v, line: $t.line}]
        else fail($t.line; "bad tag {{\($v)}}") end
    end)
  | if (.stack | length) > 1 then fail(.stack[-1].line; "unclosed {{#\(.stack[-1].k) \(.stack[-1].arg)}}")
    else .stack[0].items end;

def lookup($path; $ctx):
  ($path | split(".")) as $p
  | if $p[0] == "this" then ($ctx | if has("this") then .this | try getpath($p[1:]) catch null else null end)
    else ($vars | try getpath($p) catch null) end;

def scalar($v; $path; $line):
  if $v == null then fail($line; "unknown variable \($path)")
  elif ($v | type) == "object" then fail($line; "variable \($path) is a map, not a value")
  elif ($v | type) == "array" then
    if all($v[]; type == "string" or type == "number") then $v | map(tostring) | join(", ")
    else fail($line; "variable \($path) is a list of non-text items") end
  else $v | tostring end;

def truthy: . != null and . != false and . != "" and . != [] and . != {};

def render($items; $ctx):
  [ $items[]
    | if .k == "text" then .v
      elif .k == "var" then scalar(lookup(.arg; $ctx); .arg; .line)
      elif .k == "if" then (if lookup(.arg; $ctx) | truthy then render(.items; $ctx) else "" end)
      elif .k == "each" then
        lookup(.arg; $ctx) as $l | .items as $in | .line as $ln | .arg as $a
        | if ($l | type) != "array" then fail($ln; "{{#each \($a)}} needs a list")
          else [$l[] | render($in; $ctx + {this: .})] | join("") end
      else "" end
  ] | join("");

render(parse(tokens($tpl)); {})
