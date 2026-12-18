require "../huffman"
require "./config"
require "./match_formatter"
require "./types"

module Fingers
  struct Target
    property text : String
    property hint : String
    property offset : Tuple(Int32, Int32)

    def initialize(@text, @hint, @offset)
    end
  end

  # A match that can get a hint: where its captured text starts ({line, char}, in `input`) and the text.
  # With shared hints (reuse_hints) one candidate stands for every match of the same text, placed at the one
  # closest to the cursor
  record Candidate, offset : Tuple(Int32, Int32), text : String

  class Hinter
    @formatter : Formatter
    @patterns : Array(String)
    @alphabet : Array(String)
    @pattern : Regex | Nil
    @reuse_hints : Bool
    @cursor : Tuple(Int32, Int32) | Nil

    def initialize(
      input : Array(String),
      width : Int32,
      state : Fingers::State,
      output : Printer,
      patterns = Fingers.config.patterns,
      alphabet = Fingers.config.alphabet,
      huffman = Huffman.new,
      formatter = ::Fingers::MatchFormatter.new,
      reuse_hints = false,
      cursor : Tuple(Int32, Int32) | Nil = nil
    )
      @lines = input
      @width = width
      @target_by_hint = {} of String => Target
      @target_by_text = {} of String => Target
      @state = state
      @output = output
      @formatter = formatter
      @huffman = huffman
      @patterns = patterns
      @alphabet = alphabet
      @reuse_hints = reuse_hints
      @cursor = cursor
      @hint_by_offset = {} of Tuple(Int32, Int32) => String
      @hint_by_text = {} of String => String
    end

    def run
      regenerate_hints!
      lines[0..-2].each_with_index { |line, index| process_line(line, index, "\n") }
      process_line(lines[-1], lines.size - 1, "")

      output.flush
    end

    def lookup(hint) : Target | Nil
      target_by_hint.fetch(hint) { nil }
    end

    # private

    private getter :hint_by_offset,
      :hint_by_text,
      :offsets_by_hint,
      :input,
      :lookup_table,
      :width,
      :state,
      :formatter,
      :huffman,
      :output,
      :patterns,
      :alphabet,
      :reuse_hints,
      :target_by_hint,
      :target_by_text

    def process_line(line, line_index, ending)
      tab_positions = tab_positions_for(line)
      result = line.gsub(pattern) { |_m| replace($~, line_index) }
      initial_length = result.size
      result = expand_tabs(result, tab_positions)
      tab_correction = result.size - initial_length

      result = Fingers.config.backdrop_style + result
      double_width_correction = ((line.bytesize - line.size) / 3).round.to_i
      padding_amount = (width - line.size - double_width_correction - tab_correction)
      padding = padding_amount > 0 ? " " * padding_amount : ""
      output.print(result + padding + ending)
    end

    def pattern : Regex
      @pattern ||= Regex.new("(#{patterns.join('|')})")
    end

    # Hints like leap's labels: the matches closest to the cursor get the first (shortest) hints, in the
    # alphabet's order. A match only takes a hint that fits in its text (one that doesn't would overlap the
    # text after it), so a match too short for the hints left gets none, and uses up none: the hints are
    # generated again for the matches that got one, until every generated hint is shown
    def regenerate_hints!
      @target_by_hint.clear
      @target_by_text.clear
      hint_by_offset.clear
      hint_by_text.clear

      targets = candidates
      n = targets.size
      assigned = [] of Tuple(Candidate, String)
      5.times do
        assigned = assign(targets, ordered_hints(n))
        break if assigned.size == n || assigned.size == 0
        n = assigned.size
      end

      assigned.each do |candidate, hint|
        if reuse_hints
          hint_by_text[candidate.text] = hint
        else
          hint_by_offset[candidate.offset] = hint
        end
      end
    end

    # Greedy, closest first: each candidate takes the first hint left that fits in its text
    private def assign(targets : Array(Candidate), hints : Array(String)) : Array(Tuple(Candidate, String))
      left = hints.dup
      result = [] of Tuple(Candidate, String)
      targets.each do |candidate|
        break if left.empty?
        index = left.index { |hint| hint.size <= candidate.text.size }
        next unless index
        result << {candidate, left.delete_at(index)}
      end
      result
    end

    # `n` hints, shortest first, then in the alphabet's order (huffman returns the whole alphabet when
    # `n` fits in it)
    private def ordered_hints(n : Int32) : Array(String)
      return [] of String if n == 0
      rank = alphabet.each_with_index.to_h
      hints = huffman.generate_hints(alphabet: alphabet.clone, n: n).first(n)
      hints.sort do |a, b|
        cmp = a.size <=> b.size
        next cmp unless cmp == 0
        a.chars.map { |c| rank[c.to_s]? || 0 } <=> b.chars.map { |c| rank[c.to_s]? || 0 }
      end
    end

    # Every match that can get a hint, sorted by distance from the cursor (by line, then by char; a tie goes
    # to the one below, like leap). Without a cursor, from the end of the last line
    private def candidates : Array(Candidate)
      all = [] of Candidate
      lines.each_with_index do |line, line_index|
        line.scan(pattern) do |match|
          text = captured_text_for_match(match)
          next if too_short?(text)
          all << Candidate.new(offset_for_match(match, line_index, text), text)
        end
      end

      cursor_line, cursor_char = @cursor || {lines.size - 1, lines.last?.try(&.size) || 0}
      sorted = all.sort_by do |c|
        line, char = c.offset
        {(line - cursor_line).abs, line < cursor_line ? 1 : 0, (char - cursor_char).abs, char}
      end

      return sorted unless reuse_hints

      seen = Set(String).new
      sorted.select { |c| seen.add?(c.text) }
    end

    private def offset_for_match(match, line_index, captured_text) : Tuple(Int32, Int32)
      relative_capture_offset = relative_capture_offset_for_match(match, captured_text)
      {line_index, match.begin(0) + (relative_capture_offset ? relative_capture_offset[0] : 0)}
    end

    def replace(match, line_index)
      text = match[0]

      captured_text = captured_text_for_match(match)
      relative_capture_offset = relative_capture_offset_for_match(match, captured_text)

      absolute_offset = offset_for_match(match, line_index, captured_text)

      # No hint: too short for any (see `candidates`, `assign`)
      hint = reuse_hints ? hint_by_text[captured_text]? : hint_by_offset[absolute_offset]?
      return text unless hint

      build_target(captured_text, hint, absolute_offset)

      if !state.input.empty? && !hint.starts_with?(state.input)
        return text
      end

      formatter.format(
        hint: hint,
        highlight: text,
        selected: state.selected_hints.includes?(hint),
        offset: relative_capture_offset
      )
    end

    # A single char isn't worth a hint: vim's ~ lines, a status flag
    MIN_MATCH_SIZE = 2

    def too_short?(text)
      text.size < MIN_MATCH_SIZE
    end

    def captured_text_for_match(match)
      match["match"]? || match[0]
    end

    def relative_capture_offset_for_match(match, captured_text)
      return nil unless match["match"]?

      match_start, match_end = {match.begin(0), match.end(0)}
      capture_start, capture_end = find_capture_offset(match).not_nil!
      {capture_start - match_start, captured_text.size}
    end

    def build_target(text, hint, offset)
      target = Target.new(text, hint, offset)

      target_by_hint[hint] = target
      target_by_text[text] = target

      target
    end

    def find_capture_offset(match : Regex::MatchData) : Tuple(Int32, Int32) | Nil
      index = capture_indices.find { |i| match[i]? }

      return nil unless index

      {match.begin(index), match.end(index)}
    end

    getter capture_indices : Array(Int32) do
      pattern.name_table.compact_map { |k, v| v == "match" ? k : nil }
    end

    def tab_positions_for(line)
      positions = [] of Int32
      offset = 0

      loop do
        index = line.index("\t", offset)

        break unless index
        positions << index
        offset = index + 1
      end

      positions
    end

    def expand_tabs(line, tab_positions)
      correction = 0
      line.gsub(/\t/) do |_|
        tab_position = tab_positions.shift?
        next "\t" unless tab_position
        spaces = 8 - ((tab_position + correction) % 8)
        correction += spaces - 1
        " " * spaces
      end
    end

    private property lines : Array(String)
  end
end
