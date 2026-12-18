require 'base64'
require 'json'
require 'securerandom'
require_relative 'sampling'

module Citron
  # Text turns, images and function calls in the Qwen4 GGUF chat template.
  class Chat
    IMAGE = '<|vision_start|><|image_pad|><|vision_end|>'

    # Message text is marked in the rendered prompt with bytes that valid UTF-8
    # never contains, so that the tokens of its text are never read as the
    # template's delimiters (see Chat.tokens).
    OPEN = "\xFF".b.freeze
    CLOSE = "\xFE".b.freeze
    attr_reader :tools

    # The bytes of each image in the last prompt, in order of appearance.
    attr_reader :images

    # choice is an OpenAI tool_choice: "auto", "none", "required", or
    # {"type": "function", "function": {"name": ...}}, which offers only that
    # function and requires a call. The server enforces a required call by
    # making the answer open with <tool_call> (see ForcedToken).
    def initialize(messages, tools, choice)
      raise ArgumentError, 'messages must be a nonempty array' unless messages.is_a?(Array) && !messages.empty?
      name = choice.dig('function', 'name') if choice.is_a?(Hash) && choice['type'] == 'function' && choice['function'].is_a?(Hash)
      unless %w[auto none required].include?(choice) || identifier?(name)
        raise ArgumentError, 'tool_choice must be auto, none, required or a function'
      end
      raise ArgumentError, 'tools must be an array' unless tools.is_a?(Array)
      @messages = messages
      @tools = choice == 'none' ? [] : tools
      @defs = {}
      @schemas = @tools.to_h do |tool|
        f = tool['function'] if tool.is_a?(Hash) && tool['type'] == 'function'
        raise ArgumentError, 'expected a function tool definition' unless f.is_a?(Hash) && identifier?(f['name'])
        params = f.fetch('parameters', {})
        raise ArgumentError, 'expected function parameters schema' unless params.is_a?(Hash) && params.fetch('properties',{}).is_a?(Hash)
        defs = params['$defs'] || params['definitions']
        @defs[f['name']] = defs.is_a?(Hash) ? defs : {}
        [f['name'],params.fetch('properties',{})]
      end
      if name
        raise ArgumentError, "tool_choice names an unknown function: #{name}" unless @schemas.key?(name)
        @tools = @tools.select { |tool| tool['function']['name'] == name }
        @schemas = @schemas.slice(name)
      end
      @required = choice == 'required' || !name.nil?
      raise ArgumentError, 'tool_choice requires a call but no tools were given' if @required && @tools.empty?
    end

    # Whether the request needs a function call (tool_choice).
    def required? = @required

    def prompt(sampling)
      header = "<|im_start|>system\nReasoning effort is set to #{Sampling::DEFAULT_EFFORT}."
      unless @tools.empty?
        header << "\n\n# Tools\n\nYou may call one or more functions to assist with the user query.\n\n"
        header << "You are provided with function signatures within <tools></tools> XML tags:\n<tools>\n"
        @tools.each { |tool| header << "#{plain(Chat.tojson(tool))}\n" }
        header << "</tools>\n\nIf you choose to call a function, use exactly this format:\n"
        header << "<tool_call>\n<function={function-name}>\n<parameter={parameter-name}>\n{parameter-value}\n</parameter>\n</function>\n</tool_call>"
      end
      @images = []
      turns = @messages.map do |msg|
        raise ArgumentError, 'invalid chat message' unless msg.is_a?(Hash) && %w[system developer user assistant tool].include?(msg['role'])
        role = msg['role'] == 'developer' ? 'system' : msg['role']
        content = msg['content']
        if content.is_a?(Array)
          content = content.map do |part|
            raise ArgumentError, 'expected a text or image content part' unless part.is_a?(Hash) && %w[text image_url].include?(part['type'])
            next plain(part['text']) if part['type'] == 'text'
            @images << image_bytes(part['image_url'])
            IMAGE
          end.join
        end
        content = '' if content.nil? && role == 'assistant' && msg['tool_calls'].is_a?(Array)
        unless msg['content'].is_a?(Array)
          checked(content)
          content = plain(role == 'assistant' ? content.strip : content)
        end
        if role == 'assistant'
          content = "<think>#{plain(checked(msg.fetch('reasoning_content','')).strip)}</think>#{content}"
          calls = msg.fetch('tool_calls', [])
          raise ArgumentError, 'tool_calls must be an array' unless calls.is_a?(Array)
          calls.each { |call| content << render_call(call) }
        elsif role == 'tool'
          content += "\n"
        end
        "<|im_start|>#{role}\n#{content}<|im_end|>\n"
      end
      sampling.format_prompt(header + "<|im_end|>\n" + turns.join)
    end

    # The tokens of a prompt rendered by #prompt. As llama.cpp does, the text of
    # special tokens (SPECIALS, from Vocab.specials) is matched first, longest
    # first, and the text between them is tokenized as ordinary text. Within
    # message text only user-defined tokens are matched, as llama.cpp does when
    # not parsing special tokens, so that a message can mention <|im_end|>
    # without ending itself. Without such mentions, the tokens are those of the
    # unmarked prompt tokenized whole.
    def self.tokens(vocab, specials, marked)
      text = +''.b
      spans = []
      position = 0
      while (open = marked.index(OPEN, position))
        close = marked.index(CLOSE, open + 1) or raise ArgumentError, 'unterminated message text'
        text << marked.byteslice(position, open - position)
        spans << [text.bytesize, text.bytesize + close - open - 1]
        text << marked.byteslice(open + 1, close - open - 1)
        position = close + 1
      end
      text << marked.byteslice(position, marked.bytesize - position)
      inside = ->(from, to) do
        i = spans.bsearch_index { |_, finish| finish > from }
        i && spans[i][0] < to
      end
      pieces = [[0, text.bytesize]]
      specials.each do |id, special, user_defined|
        needle = special.b
        next if needle.empty? || !text.include?(needle)
        pieces = pieces.flat_map do |piece|
          next [piece] if piece.is_a?(Integer)
          from, to = piece
          out = []
          search = from
          while (match = text.index(needle, search)) && match + needle.bytesize <= to
            unless user_defined || !inside.(match, match + needle.bytesize)
              search = match + 1
              next
            end
            out << [from, match] if match > from
            out << id
            from = search = match + needle.bytesize
          end
          out << [from, to] if to > from
          out
        end
      end
      ids = Vocab.tokens(vocab, 'a', true, true)
      bare = Vocab.tokens(vocab, 'a', false, false)
      cut = ids.each_cons(bare.size).find_index(bare) || 0
      head, tail = ids.first(cut), ids.drop(cut + bare.size)
      head + pieces.flat_map do |piece|
        next [piece] if piece.is_a?(Integer)
        Vocab.tokens(vocab, text.byteslice(piece[0], piece[1] - piece[0]).force_encoding(Encoding::UTF_8), false, false)
      end + tail
    end

    def parse_call(text)
      match = /\A\s*<function=([^>\n]+)>\s*(.*?)\s*<\/function>\s*\z/m.match(text)
      return unless match && (properties = @schemas[match[1]])
      args = {}
      rest = match[2]
      until rest.empty?
        param = /\A<parameter=([^>\n]+)>\n?(.*?)\n?<\/parameter>\s*/m.match(rest)
        return unless param
        key, val = param.captures
        if json_value?(properties[key], @defs.fetch(match[1], {}))
          begin
            val = JSON.parse(val)
          rescue JSON::ParserError
            # Some schemas allow either strings or other JSON values.
          end
        end
        args[key] = val
        rest = param.post_match
      end
      {id: "call_#{SecureRandom.hex(10)}", type: 'function', function: {name: match[1], arguments: JSON.generate(args)}}
    end

    private

    def identifier?(s) = s.is_a?(String) && !s.empty? && !s.match?(/[<>\r\n]/)

    # Whether a parameter's value is read as JSON rather than kept as text: a
    # type other than string, or a $ref (local definitions resolved) or
    # anyOf/oneOf/allOf branch that has one. Pydantic writes nested models as
    # {"$ref": "#/$defs/Model"}, which clients then validate as objects.
    # A schema without any type stays text, as before.
    def json_value?(schema, defs, depth = 0)
      return false unless schema.is_a?(Hash) && depth < 16
      if (ref = schema['$ref']).is_a?(String)
        name = ref[%r{\A#/(?:\$defs|definitions)/([^/]+)\z}, 1]
        return name ? json_value?(defs[name], defs, depth + 1) : true
      end
      return schema['type'] != 'string' if schema['type']
      %w[anyOf oneOf allOf].any? do |k|
        schema[k].is_a?(Array) && schema[k].any? { |s| json_value?(s, defs, depth + 1) }
      end
    end

    def checked(text)
      raise ArgumentError, 'expected text message content' unless text.is_a?(String)
      text
    end

    # Text from a message, marked for Chat.tokens.
    def plain(text)
      text = checked(text).dup.force_encoding(Encoding::UTF_8)
      text = text.scrub unless text.valid_encoding?
      text.empty? ? text.b : OPEN + text.b + CLOSE
    end

    # Images arrive inline as data URLs: the server fetches nothing.
    def image_bytes(image)
      url = image.is_a?(Hash) ? image['url'] : image
      match = %r{\Adata:image/[\w.+-]+;base64,(.*)\z}m.match(url.to_s)
      raise ArgumentError, 'expected an image as a base64 data URL' unless match
      Base64.decode64(match[1])
    end

    def render_call(call)
      f = call['function'] if call.is_a?(Hash) && call['type'] == 'function'
      raise ArgumentError, 'invalid assistant tool call' unless f.is_a?(Hash) && identifier?(f['name'])
      args = f['arguments']
      args = JSON.parse(args) if args.is_a?(String)
      raise ArgumentError, 'function arguments must be a JSON object' unless args.is_a?(Hash)
      result = "<tool_call>\n<function=#{plain(f['name'])}>\n"
      args.each do |key,value|
        raise ArgumentError, 'invalid parameter name' unless identifier?(key)
        result << "<parameter=#{plain(key)}>\n#{plain(checked(value.is_a?(String) ? value : Chat.tojson(value)))}\n</parameter>\n"
      end
      result + "</function>\n</tool_call>"
    end

    # The GGUF template's tojson filter as llama.cpp and Hugging Face render
    # it, i.e. Python's json.dumps: ", " and ": " separators, non-ASCII kept.
    # The model saw tool schemas spaced this way in training; compact JSON
    # measurably weakens tool calling with reasoning off.
    def self.tojson(value)
      case value
      when Hash then '{' + value.map { |k, v| "#{JSON.generate(k.to_s)}: #{tojson(v)}" }.join(', ') + '}'
      when Array then '[' + value.map { |v| tojson(v) }.join(', ') + ']'
      else JSON.generate(value)
      end
    end
  end
end
