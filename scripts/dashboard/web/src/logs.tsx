import { useCallback, useEffect, useRef, useState } from "react";
import { Checkbox, NativeSelect, TextInput } from "@mantine/core";
import { Card, Linkified, useNav } from "./common";
import { useDash, type LogMsg } from "./store";

const base = (n: string) => n.replace(/^shared\//, "");
const order = (n: string) => (base(n) === "gate.log" ? 0 : /^run-[^/]*\.log$/.test(base(n)) ? 1 : 2);

/** The open log. While "follow" is on and the socket is up the server sends the tail once, then only the lines added
 *  (and the tail again if the file is replaced or rotated). Otherwise it is fetched once over HTTP. */
export default function Logs() {
  const { sel, epoch, connected, send, socketUp, onLog } = useDash();
  const { wantedLog, clearWanted } = useNav();
  const [names, setNames] = useState<string[]>([]);
  const [name, setName] = useState("");
  const [pretty, setPretty] = useState(true), [grep, setGrep] = useState(""), [tail, setTail] = useState("500"), [follow, setFollow] = useState(true);
  const [lines, setLines] = useState<string[]>([]);
  const box = useRef<HTMLDivElement>(null), once = useRef(false), linesRef = useRef<string[]>([]);

  // the list of logs: again when the project changes or a status push arrives
  useEffect(() => {
    let live = true;
    fetch("/api/logs?project=" + encodeURIComponent(sel)).then((r) => r.json()).then((l: Array<{ name: string }>) => {
      if (!live) return;
      const files = l.map((e) => e.name).sort((a, b) => order(a) - order(b) || (base(a) < base(b) ? 1 : -1));
      setNames((old) => (old.join() === files.join() ? old : files));
      setName((cur) => {
        const want = wantedLog || cur;
        return files.includes(want) ? want : files[0] || "";
      });
      if (wantedLog) clearWanted();
    }).catch(() => {});
    return () => { live = false; };
  }, [sel, epoch, wantedLog, clearWanted]);

  const slugOf = (name.match(/^project\/([^/]+)\//) || [])[1];
  const paint = useCallback((next: string[]) => {
    const b = box.current, atEnd = !b || b.scrollTop + b.clientHeight >= b.scrollHeight - 40;
    linesRef.current = next; setLines(next);
    requestAnimationFrame(() => { const x = box.current; if (x && follow && (atEnd || !once.current)) { x.scrollTop = x.scrollHeight; once.current = true; } });
  }, [follow]);

  // load: follow over the socket, or fetch once
  useEffect(() => {
    if (!name) return;
    once.current = false;
    if (follow && socketUp()) { send({ type: "follow", name, tail: +tail, grep, pretty }); return; }
    send({ type: "unfollow" });
    let live = true;
    const q = new URLSearchParams({ name, tail, grep, pretty: pretty ? "1" : "0", project: sel });
    fetch("/api/log?" + q).then((r) => r.text()).then((t) => { if (live) paint(t.split("\n")); }).catch(() => {});
    return () => { live = false; };
  }, [name, pretty, grep, tail, follow, sel, connected]); // eslint-disable-line react-hooks/exhaustive-deps

  useEffect(() => onLog((m: LogMsg) => {
    if (m.name !== name || !follow) return;
    if (m.reset) paint(m.text ? m.text.split("\n") : []);
    else if (m.text) paint(linesRef.current.concat(m.text.split("\n")).slice(-+tail));
  }), [onLog, name, follow, tail, paint]);

  useEffect(() => () => { send({ type: "unfollow" }); }, [send]); // leaving the tab stops the following

  const raw = name ? "/api/log?" + new URLSearchParams({ name, tail: "20000", project: sel }) : undefined;
  return (
    <Card>
      <div className="row">
        <NativeSelect aria-label="log" value={name} onChange={(e) => setName(e.currentTarget.value)} data={names} className="logsel" />
        <Checkbox label="readable" checked={pretty} onChange={(e) => setPretty(e.currentTarget.checked)} className="tap" />
        <TextInput placeholder="filter" aria-label="filter" value={grep} onChange={(e) => setGrep(e.currentTarget.value)} />
        <NativeSelect aria-label="lines" value={tail} onChange={(e) => setTail(e.currentTarget.value)} data={["200", "500", "2000", "10000"]} />
        <Checkbox label="follow" checked={follow} onChange={(e) => setFollow(e.currentTarget.checked)} className="tap" />
        <a href={raw} target="_blank" rel="noopener" className="tap">raw</a>
      </div>
      <div className="logbox" ref={box} data-testid="logbox"><pre><Linkified text={lines.join("\n")} slug={slugOf} /></pre></div>
    </Card>
  );
}
