local Cdb = require("scoper.cdb")
local Path = require("scoper.path")
local Util = require("scoper.util")
local Records = require("scoper.records")

describe("cross-scope compilation index", function()
  local root, cc, index, rows, serial
  local function save()
    assert(Util.atomic_write(cc, { vim.json.encode(rows) }))
  end
  local function filter(include, native)
    serial = serial + 1
    return Cdb.run({
      root = root,
      cc = cc,
      scope = { include = { include }, exclude = {} },
      meta = { source = Cdb.stamp(cc) },
      out_dir = root .. "/out/" .. serial,
      index_path = index,
      require_native_directory = native,
    })
  end
  local function contents(result)
    assert.is_string(result.dir, result.info)
    return table.concat(vim.fn.readfile(result.dir .. "/compile_commands.json"), "\n")
  end
  before_each(function()
    root = Path.normalize(vim.fn.tempname())
    vim.fn.mkdir(root, "p")
    cc, index, serial = root .. "/commands.json", root .. "/index", 0
    rows = {
      { directory = root, file = "a/one.c", command = "cc one.c" },
      {
        directory = root .. "/b",
        file = "two.c",
        arguments = { "cc", string.rep("x", 270000), "two.c" },
      },
      { directory = root .. "/b", file = "two.c", command = "cc -g two.c", extra = { "ö" } },
      { directory = root .. "/a", file = "two.c", command = "cc -O2 two.c" },
    }
    save()
  end)
  after_each(function()
    vim.fn.delete(root, "rf")
  end)

  it("reuses validated offsets across roots, chunks and duplicate filenames", function()
    local first = filter("a")
    assert.equals("built", first.row_index)
    assert.same({ rows[1], rows[4] }, vim.json.decode(contents(first)))
    local second = filter("b")
    assert.equals("reused", second.row_index)
    assert.equals(2, second.kept)
    assert.equals(4, second.total)
    local expected = assert(Records.encode_file(cc, function(entry)
      return entry.directory == root .. "/b"
    end))
    assert.equals(expected, contents(second))
    local empty = filter("missing")
    assert.equals("reused", empty.row_index)
    assert.equals("[]", contents(empty))
  end)

  it("preserves both command forms and alternating build directories byte for byte", function()
    local a, b = root .. "/a/debug", root .. "/b/release"
    local rows_json, wanted = {}, {}
    for i = 1, 6 do
      local directory = i % 2 == 1 and a or b
      local file = "../src tree/unit.cpp"
      local argv = { "clang++", "-DVALUE=" .. i, file }
      local row = {
        command = "c++ -DVALUE=" .. i,
        arguments = argv,
        output = i .. ".o",
        directory = directory,
        file = file,
      }
      rows_json[i] = vim.json.encode(row)
      if directory == a then wanted[#wanted + 1] = vim.json.encode(row, { sort_keys = true }) end
    end
    assert(Util.atomic_write(cc, { "[" .. table.concat(rows_json, ",") .. "]" }))
    local result = filter("a/src tree")
    assert.equals(3, result.kept)
    assert.equals("[" .. table.concat(wanted, ",") .. "]", contents(result))
  end)

  it("decodes and validates repeating escaped native directories once per scan", function()
    local commands = {}
    for i = 1, 20 do
      local dir = root .. "/build " .. i % 2
      commands[i] = vim.json.encode({ directory = dir, command = "cc", file = "x.c" })
    end
    local bytes = ("[" .. table.concat(commands, ",") .. "]"):gsub("/build ", "\\/build ")
    assert(Util.atomic_write(cc, { bytes }))
    local host = require("scoper.host")
    local decode, normalize, decoded, normalized = host.json.decode, Path.normalize, 0, 0
    host.json.decode = function(...)
      decoded = decoded + 1
      return decode(...)
    end
    Path.normalize = function(...)
      normalized = normalized + 1
      return normalize(...)
    end
    local ok, encoded, kept = pcall(Records.encode_file, cc, nil, true)
    host.json.decode, Path.normalize = decode, normalize
    assert.is_true(ok, encoded)
    assert.equals(20, kept)
    assert.equals(2, decoded)
    assert.equals(2, normalized)
    assert.are.same(vim.json.decode(bytes), vim.json.decode(encoded))
  end)

  it("rejects corruption past the first verification chunk and repairs it on retry", function()
    local write = Util.atomic_write
    Util.atomic_write = function(path, lines, create_only)
      if vim.fs.basename(path) == "compile_commands.json" then
        local bytes = lines[1]
        lines = { bytes:sub(1, -2) .. "!" }
      end
      return write(path, lines, create_only)
    end
    local ok, result = pcall(filter, "b")
    Util.atomic_write = write
    assert.is_true(ok, result)
    assert.is_true(result.stale_output)
    assert.is_nil(result.dir)
    serial = serial - 1
    assert.same({ rows[2], rows[3] }, vim.json.decode(contents(filter("b"))))
  end)

  it("rejects damaged indexes and revalidates replacements even for excluded records", function()
    assert.equals("built", filter("a").row_index)
    local bytes = vim.fn.readfile(index, "b")
    bytes[4] = "0 1 a/one.c"
    vim.fn.writefile(bytes, index, "b")
    local repaired = filter("b")
    assert.equals("built", repaired.row_index)
    assert.equals(2, repaired.kept)
    rows[1].arguments = { false }
    save()
    local bad = filter("b")
    assert.is_nil(bad.dir)
    assert.matches("invalid arguments", bad.info)
    assert.equals(2, #vim.json.decode(contents(repaired)))
  end)

  it("keeps native checks separate and skips newline-delimited path operands", function()
    rows[1].directory = "relative"
    save()
    assert.equals("built", filter("b", false).row_index)
    local strict = filter("b", true)
    assert.is_nil(strict.dir)
    assert.matches("native absolute", strict.info)
    rows[1].file = "break\nline.c"
    save()
    assert.equals("skipped", filter("b").row_index)
  end)

  it("rejects source changes during indexed reads", function()
    assert.equals("built", filter("a").row_index)
    local original, appended = Records.canonical_row, nil
    Records.canonical_row = function(...)
      Records.canonical_row = original
      -- Windows may refuse a rename over an open handle. Append valid JSON
      -- whitespace so the source size changes while the worker is reading.
      appended = vim.fn.writefile({ " " }, cc, "a")
      return original(...)
    end
    local ok, result = pcall(filter, "b")
    Records.canonical_row = original
    assert.is_true(ok, result)
    assert.equals(0, appended)
    assert.is_true(result.stale_source)
    assert.is_nil(result.dir)
    assert.equals("built", filter("b").row_index)
  end)
end)
