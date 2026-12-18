require "spec"
require "../../spec_helper.cr"
require "../../../src/fingers/hinter"
require "../../../src/fingers/state"
require "../../../src/fingers/config"

record StateDouble, selected_hints : Array(String)

class TextOutput < ::Fingers::Printer
  def initialize
    @contents = ""
  end

  def print(msg)
    self.contents += msg
  end

  def flush
  end

  property :contents
end

def generate_lines
  input = 50.times.map do
    10.times.map do
      rand.to_s.split(".").last[0..15].rjust(16, '0')
    end.join(" ")
  end.join("\n")
end

describe Fingers::Hinter do
  it "works in a grid of lines" do
    width = 100
    input = generate_lines
    output = TextOutput.new

    patterns = Fingers::BUILTIN_PATTERNS.values.to_a
    alphabet = "asdf".split("")

    hinter = Fingers::Hinter.new(
      input: input.split("\n"),
      width: width,
      patterns: patterns,
      state: ::Fingers::State.new,
      alphabet: alphabet,
      output: output,
    )
  end

  it "only highlights captured groups" do
    width = 100
    input = "
On branch ruby-rewrite-more-like-crystal-rewrite-amirite
Your branch is up to date with 'origin/ruby-rewrite-more-like-crystal-rewrite-amirite'.

Changes to be committed:
  (use \"git restore --staged <file>...\" to unstage)
        modified:   spec/lib/fingers/match_formatter_spec.cr

Changes not staged for commit:
  (use \"git add <file>...\" to update what will be committed)
  (use \"git restore <file>...\" to discard changes in working directory)
        modified:   .gitignore
        modified:   spec/lib/fingers/hinter_spec.cr
        modified:   spec/spec_helper.cr
        modified:   src/fingers/cli.cr
        modified:   src/fingers/dirs.cr
        modified:   src/fingers/match_formatter.cr
    "
    output = TextOutput.new

    patterns = Fingers::BUILTIN_PATTERNS.values.to_a
    patterns << "On branch (?<capture>.*)"
    alphabet = "asdf".split("")

    hinter = Fingers::Hinter.new(
      input: input.split("\n"),
      width: width,
      patterns: patterns,
      state: ::Fingers::State.new,
      alphabet: alphabet,
      output: output,
    )
  end

  it "only reuses hints when allow duplicates is false" do
    width = 100
    output = TextOutput.new

    patterns = Fingers::BUILTIN_PATTERNS.values.to_a
    alphabet = "asdf".split("")

    input = "
          modified:   src/fingers/cli.cr
          modified:   src/fingers/cli.cr
          modified:   src/fingers/cli.cr
    "

    hinter = Fingers::Hinter.new(
      input: input.split("\n"),
      width: width,
      patterns: patterns,
      state: ::Fingers::State.new,
      alphabet: alphabet,
      output: output,
      reuse_hints: false
    )

    hinter.run
  end

  it "can rerender when not reusing hints" do
    width = 100
    output = TextOutput.new

    patterns = Fingers::BUILTIN_PATTERNS.values.to_a
    alphabet = "asdf".split("")

    input = "
          modified:   src/fingers/cli.cr
          modified:   src/fingers/cli.cr
          modified:   src/fingers/cli.cr
    "

    hinter = Fingers::Hinter.new(
      input: input.split("\n"),
      width: width,
      patterns: patterns,
      state: ::Fingers::State.new,
      alphabet: alphabet,
      output: output,
      reuse_hints: false
    )

    hinter.run
    hinter.run
  end

  it "gives the first hints to the matches closest to the cursor, like leap" do
    output = TextOutput.new
    hinter = Fingers::Hinter.new(
      input: ["aaa bbb", "ccc ddd"],
      width: 100,
      patterns: ["\\w+"],
      state: ::Fingers::State.new,
      alphabet: "fjdk".split(""),
      output: output,
      cursor: {1, 5},
    )
    hinter.run

    hinter.lookup("f").not_nil!.text.should eq("ddd")
    hinter.lookup("j").not_nil!.text.should eq("ccc")
    hinter.lookup("d").not_nil!.text.should eq("bbb")
    hinter.lookup("k").not_nil!.text.should eq("aaa")
  end

  it "goes from the end of the last line without a cursor" do
    output = TextOutput.new
    hinter = Fingers::Hinter.new(
      input: ["aaa bbb", "ccc ddd"],
      width: 100,
      patterns: ["\\w+"],
      state: ::Fingers::State.new,
      alphabet: "fjdk".split(""),
      output: output,
    )
    hinter.run

    hinter.lookup("f").not_nil!.text.should eq("ddd")
  end

  it "skips matches too short for their hint without wasting the hint" do
    output = TextOutput.new
    # 2 letters, 7 matches: hints need up to 3 letters, which the far 2-char matches can't show
    lines = ["ab cd ef gh", "longer1 longer2 longer3"]
    hinter = Fingers::Hinter.new(
      input: lines,
      width: 100,
      patterns: ["\\w+"],
      state: ::Fingers::State.new,
      alphabet: "fj".split(""),
      output: output,
      cursor: {1, 0},
    )
    hinter.run

    hints = %w[f j ff fj jf jj fff ffj fjf fjj jff jfj jjf jjj].select { |h| hinter.lookup(h) }
    targets = hints.map { |h| {h, hinter.lookup(h).not_nil!} }
    # Every hint fits in its text
    targets.each { |h, t| (h.size <= t.text.size).should be_true }
    # The hints are prefix-free (each one can be typed)
    hints.each { |a| hints.each { |b| (a != b && b.starts_with?(a)).should be_false } }
    # The closest match gets the first one
    hinter.lookup(hints.min_by { |h| {h.size, h} }).not_nil!.text.should eq("longer1")
  end

  it "shares a hint between identical texts when reusing hints" do
    output = TextOutput.new
    hinter = Fingers::Hinter.new(
      input: ["same other", "same"],
      width: 100,
      patterns: ["\\w+"],
      state: ::Fingers::State.new,
      alphabet: "fjdk".split(""),
      output: output,
      reuse_hints: true,
      cursor: {1, 0},
    )
    hinter.run

    hinter.lookup("f").not_nil!.text.should eq("same")
    hinter.lookup("j").not_nil!.text.should eq("other")
    hinter.lookup("d").should be_nil
  end
end
