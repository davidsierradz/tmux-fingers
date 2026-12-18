require "cling"
require "./base"
require "../hinter"
require "../view"
require "../state"
require "../input_socket"
require "../../tmux"

module Fingers::Commands
  class PanePrinter < Fingers::Printer
    @pane_tty : String
    @file : File

    def initialize(pane_tty)
      @pane_tty = pane_tty
      @file = File.open(@pane_tty, "w")
    end

    def print(msg)
      @file.print(msg)
    end

    def flush
      @file.flush
    end
  end

  class Start < Cling::Command
    @original_options : Hash(String, String) = {} of String => String
    @last_key_table : String = "root"
    @last_pane_id : String | Nil
    @mode : String = "default"
    @pane_id : String = ""
    @active_pane : Tmux::Pane | Nil
    @patterns : Array(String) = [] of String
    @main_action : String | Nil
    @ctrl_action : String | Nil
    @shift_action : String | Nil
    @alt_action : String | Nil

    def setup : Nil
      @name = "start"
      add_argument "pane_id",
                 description: "pane id (also accepts tmux target-pane tokens specified in tmux man pages)",
                 required: true
      add_option "mode",
                 description: "can be \"jump\" or \"default\"",
                 type: :single,
                 default: "default"

      add_option "patterns",
                 description: "comma separated list of pattern names",
                 type: :single

      add_option "main-action",
                 description: "command to which the output will be piped",
                 type: :single

      add_option "ctrl-action",
                 description: "command to which the output will be piped when holding CTRL key",
                 type: :single

      add_option "alt-action",
                 description: "command to which the output will be piped when holding ALT key",
                 type: :single

      add_option "shift-action",
                 description: "command to which the output will be pipedwhen holding SHIFT key",
                 type: :single

      add_option 'h', "help", description: "prints help"
    end

    def pre_run(arguments, options) : Bool
      if options.has?("help")
        puts help_template
        false
      else
        true
      end
    end

    def run(arguments, options) : Nil
      @mode = options.get("mode").as_s
      parse_pane_target_format!(arguments.get("pane_id").as_s)

      if options.has?("patterns")
        @patterns = patterns_from_options(options.get("patterns").as_s)
      else
        @patterns = Fingers.config.patterns.values
      end

      @main_action = options.get?("main-action").try(&.as_s)
      @ctrl_action = options.get?("ctrl-action").try(&.as_s)
      @alt_action = options.get?("alt-action").try(&.as_s)
      @shift_action = options.get?("shift-action").try(&.as_s)

      track_tmux_state

      show_hints

      if Fingers.config.benchmark_mode
        exit(0)
      end

      handle_input
      process_result
      teardown
    end

    private def patterns_from_options(pattern_names_option : String)
      pattern_names = pattern_names_option.split(",")

      result = [] of String

      pattern_names.each do |pattern_name|
        pattern = Fingers.config.patterns[pattern_name]?
        if pattern
          result << pattern
        else
          tmux.display_message("[tmux-fingers] error: Unknown pattern #{pattern_name}", 5000)
          exit 0
        end
      end

      result
    end

    private def track_tmux_state
      output = tmux.exec("display-message -t '{last}' -p '\#{pane_id};\#{client_key_table};\#{prefix};\#{prefix2}'").chomp

      last_pane_id, last_key_table, prefix, prefix2 = output.split(";")

      @last_pane_id = last_pane_id
      @last_key_table = if last_key_table.empty?
                          "root"
                        else
                          last_key_table
                        end

      @original_options["prefix"] = prefix
      @original_options["prefix2"] = prefix2
    end

    private def restore_options
      @original_options.each do |option, value|
        tmux.set_global_option(option, value)
      end
    end

    private def restore_last_key_table
      tmux.set_key_table(@last_key_table)
    end

    private def restore_last_pane
      tmux.select_pane(@last_pane_id)
      select_active_pane
    end

    private def options_to_preserve
      %w[prefix prefix2]
    end

    private def parse_pane_target_format!(pane_target_format)
      if pane_target_format.match(/^%[0-9]+$/)
        @pane_id = pane_target_format
        @active_pane = target_pane
      else
        @pane_id = tmux.exec("display-message -t #{pane_target_format} -p '\#{pane_id}'").chomp
        @active_pane = tmux.list_panes("\#{pane_active}", target_pane.window_id).first
      end
    end

    private def show_hints
      # It is very important to resize the window at this point to match the
      # dimensions of the target pane. Otherwise weird linejumping will occur
      # when we have wrapped lines.
      tmux.resize_window(
        fingers_window.window_id,
        target_pane.pane_width,
        target_pane.pane_height,
      ) if needs_resize?

      # Swapping panes with -Z flag causes some issues with rendering panes
      # with tabs or double width characters
      if target_pane.window_zoomed_flag
        tmux.swap_panes(fingers_window.pane_id, target_pane.pane_id)
        view.render
      else
        view.render
        tmux.swap_panes(fingers_window.pane_id, target_pane.pane_id)
      end
    end

    private def handle_input
      input_socket = InputSocket.new

      tmux.disable_prefix
      tmux.set_key_table "fingers"

      input_socket.on_input do |input|
        view.process_input(input)
        break if state.exiting
      end
    end

    private def process_result
      return unless state.result

      match = hinter.lookup(state.input)

      ActionRunner.new(
        hint: state.input,
        modifier: state.modifier,
        match: state.result,
        original_pane: active_pane,
        offset: match ? physical_offset(match.not_nil!.offset) : nil,
        mode: mode,
        main_action: @main_action,
        ctrl_action: @ctrl_action,
        alt_action: @alt_action,
        shift_action: @shift_action,
      ).run

      tmux.display_message("Copied: #{state.result}", 1000) if should_notify? && !jumped?
    rescue e
      Log.error { "Error processing result: #{e.message}" }

      tmux.display_message("#[bg=red,fg=white,bold][tmux-fingers]#[bg=red,fg=black,nobold] #{e.message}".ljust(target_pane.pane_width * 2, ' '), 3000)
    end

    # Whether the action picked for the result is a jump (state.modifier is "main", "shift", "alt" or "ctrl")
    private def jumped? : Bool
      mode == "jump" || action_for(state.modifier) == ":jump:"
    end

    private def action_for(modifier : String) : String | Nil
      case modifier
      when "main"  then @main_action || Fingers.config.main_action
      when "shift" then @shift_action || Fingers.config.shift_action
      when "alt"   then @alt_action || Fingers.config.alt_action
      when "ctrl"  then @ctrl_action || Fingers.config.ctrl_action
      end
    end

    # A `:jump:` action in default mode needs a target per match: identical texts sharing a hint (fine to
    # copy) would land on only one of them
    private def jump_action? : Bool
      %w[main shift alt ctrl].any? { |modifier| action_for(modifier) == ":jump:" }
    end

    # Default mode captures with wrapped lines joined (-J), so a match's offset is {joined line, char}.
    # A jump moves through the pane's physical rows: capture them too (-N keeps a wrapped row's trailing
    # spaces, so the rows of a wrapped line add up to it, char for char) and find the row and the char
    # within it. Jump mode captures physical rows already
    private def physical_offset(offset : Tuple(Int32, Int32)) : Tuple(Int32, Int32)
      return offset if mode == "jump"

      line, column = offset
      rows = physical_rows

      row = 0
      pane_contents.each_with_index do |joined, index|
        break if index == line
        row += rows_spanned(joined, rows, row)
      end

      (rows_spanned(pane_contents[line], rows, row) - 1).times do
        break if column < rows[row].size
        column -= rows[row].size
        row += 1
      end

      {row, column}
    end

    # The other way around: a physical {row, cell} (the cursor) as {joined line, char}, so hints can go
    # closest first, like leap's labels. Cells are taken as chars (off by one per wide char before it)
    private def joined_offset(row : Int32, column : Int32) : Tuple(Int32, Int32)
      return {row, column} if mode == "jump"

      rows = physical_rows
      start = 0
      pane_contents.each_with_index do |joined, index|
        span = rows_spanned(joined, rows, start)
        if row < start + span
          chars = (start...row).sum { |r| rows[r]?.try(&.size) || 0 }
          return {index, chars + column}
        end
        start += span
      end
      {pane_contents.size - 1, column}
    end

    # The pane's physical rows, captured once like pane_contents (-N keeps a wrapped row's trailing spaces)
    private getter physical_rows : Array(String) do
      tmux.capture_pane(target_pane, join: false, trailing: true).split("\n")
    end

    # The cursor as {joined line, char}: the copy mode cursor in copy mode (its row counts from the top of
    # the view, as the capture does). Nil if tmux doesn't answer: hints then go from the bottom
    private def hint_cursor : Tuple(Int32, Int32) | Nil
      format = "\#{?pane_in_mode,\#{copy_cursor_y} \#{copy_cursor_x},\#{cursor_y} \#{cursor_x}}"
      values = `tmux display-message -p -t #{target_pane.pane_id} '#{format}'`.split.map(&.to_i?)
      return nil unless values.size == 2 && values.all?
      joined_offset(values[0].not_nil!, values[1].not_nil!)
    end

    # Physical rows (from `start`) a joined line takes up: until their chars add up to it, at least one
    private def rows_spanned(joined : String, rows : Array(String), start : Int32) : Int32
      count = 0
      chars = 0
      while row = rows[start + count]?
        chars += row.size
        count += 1
        break if chars >= joined.size
      end
      {count, 1}.max
    end

    private def select_active_pane
      tmux.select_pane(active_pane.pane_id)
    end

    private def needs_resize?
      pane_width = target_pane.pane_width.to_i
      pane_contents.any? do |line|
        line.bytesize > line.size || line.size > pane_width
      end
    end

    private def teardown
      tmux.swap_panes(fingers_pane_id, target_pane.pane_id)
      tmux.kill_pane(fingers_pane_id)

      restore_last_pane
      restore_last_key_table
      restore_options
    end

    private getter target_pane : Tmux::Pane do
      tmux.find_pane_by_id(@pane_id).not_nil!
    end

    private getter active_pane : Tmux::Pane do
      @active_pane.not_nil!
    end

    private getter mode : String do
      @mode.not_nil!
    end

    private getter fingers_window : Tmux::Window do
      tmux.create_window("[fingers]", "cat", 80, 24)
    end

    private getter fingers_pane_id : String do
      fingers_window.pane_id
    end

    private getter pane_printer : PanePrinter do
      PanePrinter.new(fingers_window.pane_tty)
    end

    private getter state : Fingers::State do
      ::Fingers::State.new
    end

    private getter hinter : Hinter do
      Fingers::Hinter.new(
        input: pane_contents,
        patterns: @patterns,
        width: target_pane.pane_width.to_i,
        state: state,
        output: pane_printer,
        reuse_hints: mode != "jump" && !jump_action?,
        cursor: hint_cursor,
      )
    end

    private getter pane_contents : Array(String) do
      tmux.capture_pane(target_pane, join: mode != "jump").split("\n")
    end

    private getter view : View do
      ::Fingers::View.new(
        hinter: hinter,
        state: state,
        output: pane_printer,
        original_pane: target_pane,
        tmux: tmux,
        mode: mode,
      )
    end

    private getter tmux : Tmux do
      Tmux.new("3.3a")
    end

    private def should_notify?
      !state.result.empty? && Fingers.config.show_copied_notification == "1"
    end
  end
end
