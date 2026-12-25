import { describe, expect, test } from "bun:test";
import { parseJson } from "../atlas/json.ts";
import { type Machine, type Transition, validateAtlas } from "../atlas/schema.ts";
import { reportWith, sources, voice } from "./fixture.ts";

const step = (m: Machine, i: number) => m.transitions[i] as Transition;

describe("machine rules", () => {
  test("the fixture is clean", () => {
    expect(reportWith(() => {})).toEqual({ errors: [], warnings: [] });
  });

  const broken: [string, (m: Machine) => unknown, string][] = [
    ["id is not the file name", (m) => { m.id = "other"; }, '"id" is "other" but the file is named voice.json'],
    ["id is not kebab-case", (m) => { m.id = "Voice_1"; }, '"id" must be kebab-case'],
    ["subsystem is not the directory", (m) => { m.subsystem = "midi"; }, "the directory is digital/"],
    ["unknown kind", (m) => { Object.assign(m, { kind: "fsm" }); }, '"kind" must be one of lifecycle, dispatcher, sequence, protocol'],
    ["unknown version", (m) => { m.since = "10"; }, '"since" must be one of'],
    ["misspelt field", (m) => { Object.assign(step(m, 0), { guards: "bytes > 0" }); }, 'transitions[0] (empty -> ready on load): unknown field "guards"'],
    ["doc is not a sentence", (m) => { step(m, 0).doc = "The image is accepted"; }, "it must end with a full stop"],
    ["doc is missing", (m) => { Object.assign(m.states[0] as object, { doc: undefined }); }, 'states[0] empty: "doc" must be a sentence: it is missing'],
    ["em dash", (m) => { m.summary = "A voice \u2014 one sound at a time."; }, "contains an em dash"],
    ["bad role", (m) => { Object.assign(m.variables[0] as object, { role: "in" }); }, 'variables[0] bytes: "role" must be one of input, internal, output'],
    ["init outside the range", (m) => { Object.assign(m.variables[1] as object, { init: 9 }); }, '"init" 9 is outside 0..8'],
    ["bool starts at 2", (m) => { Object.assign(m.variables[3] as object, { init: 2 }); }, "a bool starts at 0 or 1"],
    ["variable declared twice", (m) => { m.variables.push({ ...(m.variables[0] as Machine["variables"][number]) }); }, "variables[4] bytes: declared twice"],
    ["initial is not a state", (m) => { m.initial = "nowhere"; }, '"initial" must name a state'],
    ["unused event", (m) => { m.events.push({ id: "spare", label: "Spare", doc: "Nothing ever uses it." }); }, "event spare is never used"],
    ["undeclared event", (m) => { step(m, 0).event = "lod"; }, '"event" is not declared: "lod"'],
    ["unknown target", (m) => { step(m, 0).to = "redy"; }, '"to" names no state: "redy"'],
    ["leaves a final state", (m) => { m.transitions.push({ ...step(m, 2), from: "released" }); }, "leaves the final state released"],
    ["wildcard target alone", (m) => { step(m, 4).to = "*"; }, '"to": "*" is only allowed with "from": "*"'],
    ["wildcard without event", (m) => { Object.assign(step(m, 11), { event: undefined }); }, 'a "*" transition needs an event'],
    ["guard does not parse", (m) => { step(m, 0).guard = "bytes >"; }, "guard: expected a value but found the end"],
    ["guard names no variable", (m) => { step(m, 0).guard = "length > 0"; }, "guard uses the undeclared variable length"],
    ["action names no variable", (m) => { step(m, 2).actions = ["rest = loop_count"]; }, "action assigns the undeclared variable rest"],
    ["src is missing", (m) => { Object.assign(step(m, 0), { src: undefined }); }, '"src" must be { "file", "at" }'],
    ["cited text is gone", (m) => { step(m, 0).src.at = "self.loaded = maybe;"; }, '"at" is not in src/voice.zig'],
    ["cited text is ambiguous", (m) => { step(m, 0).src.at = "self.done = false;"; }, '"at" occurs 2 times in src/voice.zig (lines 14, 19)'],
    ["cited file is outside", (m) => { step(m, 0).src.file = "../fixture.ts"; }, "../fixture.ts is not a file in the repository"],
    ["symbol is gone", (m) => { Object.assign(m.sources[1] as object, { symbol: "Voice.begin" }); }, "no fn, type or constant named begin in Voice in src/voice.zig"],
    ["choice exit with an event", (m) => { step(m, 8).event = "start"; }, "choice state at-end has an exit with an event"],
    ["choice guards leave a gap", (m) => { step(m, 8).guard = "left > 1"; }, "choice state at-end: no exit guard holds when loop_count ="],
    ["unreachable state", (m) => { m.states.push({ id: "limbo", label: "Limbo", doc: "Nothing leads to this state." }); }, "state limbo is unreachable from empty"],
    ["related to itself", (m) => { m.related = ["voice"]; }, '"related" lists the machine itself'],
  ];
  test.each(broken)("%s", (_, change, message) => {
    expect(reportWith(change).errors.join("\n")).toContain(message);
  });

  test("a step that an earlier one always beats is a warning", () => {
    const { errors, warnings } = reportWith((m) => m.transitions.push({ ...step(m, 1), guard: "bytes == 1" }));
    expect(errors).toEqual([]);
    expect(warnings.join()).toContain("transitions[12] (empty -> empty on load) can never run");
  });

  test("junk in place of a machine is reported, not thrown", () => {
    for (const junk of [null, 3, "x", [], {}, { transitions: [null, 1], states: {}, sources: [{}] }]) expect(reportWith((m) => { for (const k of Object.keys(m)) Reflect.deleteProperty(m, k); Object.assign(m, junk); }).errors.length).toBeGreaterThan(0);
  });

  test("relations and ids are checked across files", () => {
    const m = voice();
    expect(validateAtlas([m, m], new Set(["voice"]))).toEqual(['voice: "related" names no machine: tick', "voice: the id is used by two files", 'voice: "related" names no machine: tick']);
  });
});

describe("citations", () => {
  test("text resolves to its line", () => {
    expect(sources.cite("src/voice.zig", "self.loaded = true;")).toEqual({ line: 13 });
  });
  test("a near miss names the closest line", () => {
    expect(sources.cite("src/voice.zig", "self.loaded = true")).toEqual({ line: 13 });
    expect(JSON.stringify(sources.cite("src/voice.zig", "if (bytes == 1) return false;"))).toContain("Closest is line 12");
  });
  test("symbols resolve to declarations, inside a type when asked", () => {
    expect(sources.symbol("src/voice.zig", "Voice.start")).toEqual({ line: 17 });
    expect(sources.symbol("src/voice.zig", "Timer.start")).toEqual({ line: 51 });
    expect(sources.symbol("src/voice.zig", "VoiceStatus")).toEqual({ line: 2 });
  });
  test("names in comments and strings are not declarations", () => {
    expect(sources.symbol("src/voice.zig", "hidden")).toHaveProperty("error");
    expect(sources.symbol("src/voice.zig", "Hidden")).toHaveProperty("error");
  });
});

describe("JSON", () => {
  test.each([
    ['{"a": 1,\n "b" 2}', "line 2, column 6: expected \":\""],
    ['{"a": 1,}', "trailing comma"],
    ['{"a": 1, "a": 2}', 'the key "a" is repeated'],
    ['{"a": [1, 2}', 'expected "," or "]"'],
    ["{} x", "text after the end"],
    ["", "found the end of the file"],
  ])("%p", (text, message) => {
    expect(() => parseJson(text)).toThrow(message);
  });
  test("accepts what JSON.parse accepts", () => {
    const text = JSON.stringify({ a: [1, -2.5e3, true, null, "\u00e9 \" \\ \n"], b: { c: {} }, d: [] }, null, 2);
    expect(parseJson(text)).toEqual(JSON.parse(text));
  });
});
