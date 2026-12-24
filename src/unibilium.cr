require "./lib_unibilium"

class Unibilium
  VERSION_MAJOR    = 2
  VERSION_MINOR    = 2
  VERSION_REVISION = 0
  VERSION          = [VERSION_MAJOR, VERSION_MINOR, VERSION_REVISION].join '.'

  getter extensions
  getter entry : EntryMethods
  getter! value : ValueMethods
  property! io : IO
  getter! output : OutputMethods

  @term : LibUnibilium::Terminfo

  private def initialize(@term)
    @extensions = Extensions.new @term
    @entry = EntryMethods.new
    @value = ValueMethods.new self
    @output = OutputMethods.new self
  end

  # Wraps a raw terminfo pointer, raising if the library returned NULL.
  #
  # `errno` is captured into a local immediately: building the error message
  # allocates, and an allocation can clobber `errno`, so it must be read first
  # to reflect why the C library failed.
  #
  # The descriptor is a *block*, not a plain argument: a plain `what` (e.g.
  # `"file #{path}"`) would allocate *between* the C call and the `Errno.value`
  # read, clobbering it before capture. Yielding defers that allocation to the
  # failure path, after `errno` is read.
  #
  # The explicit return type lets callers infer the type of an instance
  # variable assigned from a constructor (e.g. `@t = Unibilium.dummy`) without
  # an annotation, since the indirection through this helper otherwise hides it.
  private def self.checked(term : LibUnibilium::Terminfo, &) : Unibilium
    errno = Errno.value
    raise Error.new "Failed to load terminfo database (#{yield}): #{errno}" if term.null?
    new(term)
  end

  # Copies a C string returned by libunibilium into a Crystal `String`, raising
  # with the yielded message when the pointer is NULL.
  #
  # Shared NULL-guard behind every "name" getter that contracts a non-nil
  # `String` (`#name_for`, `#short_name_for`, extension name getters):
  # libunibilium returns NULL for an out-of-range id, which would otherwise be
  # dereferenced.
  #
  # The message is a *block* so it's built only on the failure path; a plain
  # argument would interpolate (and allocate) on every successful call.
  protected def self.string_or_raise(ptr : LibC::Char*, &) : String
    raise Error.new(yield) if ptr.null?
    String.new ptr
  end

  # Creates a terminfo database from the given _io_.
  def self.from_io(io) : Unibilium
    # Read through the IO's own (possibly buffered) read path rather than
    # handing a raw descriptor to `unibi_from_fd`. An `IO::FileDescriptor`
    # buffers, so its logical position need not match the kernel file offset
    # `unibi_from_fd` reads from (Crystal pulls a whole buffer ahead, or the
    # terminfo doesn't start at offset 0); `from_fd` would then consume the
    # wrong bytes and build a garbage database. Going through the IO honors its
    # position for every IO type.
    #
    # Terminfo is binary: read raw bytes (gets_to_end would mangle non-UTF-8
    # data) and pass the byte count, not String#size (the character count).
    bytes = io.getb_to_end
    checked(LibUnibilium.from_mem(bytes, bytes.size)) { "io" }
  end

  # Creates a terminfo database from the given _bytes_.
  def self.from_bytes(bytes : Bytes) : Unibilium
    checked(LibUnibilium.from_mem(bytes, bytes.size)) { "bytes" }
  end

  # Creates a terminfo database from the given file _path_.
  def self.from_file(path) : Unibilium
    checked(LibUnibilium.from_file(path)) { "file #{path}" }
  end

  # Creates a terminfo database for the terminal name found in the environment.
  #
  # Similar to `Unibilium.from_terminal(ENV["TERM"])`.
  def self.from_env : Unibilium
    checked(LibUnibilium.from_env) { "env" }
  end

  # Creates a terminfo database for the given terminal _name_.
  def self.from_terminal(name) : Unibilium
    checked(LibUnibilium.from_term(name)) { "terminal #{name}" }
  end

  # Constructs a dummy terminfo database.
  def self.dummy : Unibilium
    checked(LibUnibilium.dummy) { "dummy" }
  end

  # Constructs a dummy terminfo database and yield it to the block.
  # It ensures that the database is destroyed after the block.
  def self.with_dummy(&)
    terminfo = dummy
    begin
      yield terminfo
    ensure
      terminfo.destroy
    end
  end

  # Destroys the terminfo database.
  #
  # Subsequent calls to methods will segfault.
  # You can check if it has been destroyed with `#destroyed?`.
  def destroy
    return if @term.null?

    @extensions.destroy

    LibUnibilium.destroy(self)
    @term = LibUnibilium::Terminfo.null
  end

  # Returns `true` if the terminfo database has been destroyed.
  def destroyed?
    @term.null?
  end

  # Returns the database as a compiled terminfo entry.
  #
  # It can be directly written to a file for later use.
  def dump
    buffer = Bytes.empty
    loop do
      ret = LibUnibilium.dump(self, buffer, buffer.size)
      if ret == LibC::SizeT::MAX
        raise Error.new "Cannot convert to terminfo format."
      elsif ret > buffer.size
        buffer = Bytes.new(ret)
      else
        break
      end
    end
    buffer
  end

  # Gets the terminal name.
  def name
    ptr = LibUnibilium.get_name(self)
    ptr.null? ? nil : String.new(ptr)
  end

  # Sets the terminal name.
  #
  # `unibi_set_name` stores the pointer without copying, so the `String` backing
  # it must be kept reachable; otherwise it could be collected and `#name` would
  # read freed memory.
  @save_name : String?

  def name=(name : String)
    @save_name = name
    LibUnibilium.set_name(self, name)
  end

  # Gets the aliases.
  def aliases
    ptr = LibUnibilium.get_aliases(self)

    ary = [] of String
    # `unibi_get_aliases` is documented to return a NUL-terminated vector, but a
    # NULL vector pointer would make the `ptr.value` walk below segfault. Treat
    # a NULL vector as "no aliases".
    return ary if ptr.null?

    until ptr.value.null?
      ary << String.new(ptr.value)
      ptr += 1
    end

    ary
  end

  # Sets the aliases.
  #
  # ```
  # Unibilium.with_dummy do |t|
  #   t.aliases = ["vt100", "vt100-am"]
  #   t.aliases # => ["vt100", "vt100-am"]
  # end
  # ```
  @save_aliases : Array(LibC::Char*)?
  @save_alias_strings : Array(String)?

  def aliases=(aliases : Array(String))
    # unibi_set_aliases expects a NULL-terminated array and stores the pointer
    # without copying, so the array (and the strings it points into) must be
    # retained and must end with a null entry.
    saved = aliases.map(&.to_unsafe)
    saved << Pointer(LibC::Char).null
    @save_aliases = saved
    # `saved` holds only raw `Char*` pointers, untraced by the GC, so the
    # String objects they point into must be kept reachable separately or
    # `aliases` would read freed memory. `dup` snapshots the references so a
    # later mutation of the caller's array (unobserved by `unibi_set_aliases`,
    # which captured `saved`) can't drop a String and dangle the pointer.
    @save_alias_strings = aliases.dup
    LibUnibilium.set_aliases(self, saved)
  end

  {% for enum_type, first in {:Boolean => :Boolean_begin, :Numeric => :Numeric_begin_, :String => :String_begin_} %}
    # Raises unless _id_ is an actual {{ enum_type.id }} option, rather than one of
    # the enum's begin/end sentinels or an arbitrary integer cast to the enum.
    #
    # libunibilium asserts this, so without the check a bad id would abort the
    # whole process (or, in an `NDEBUG` build, yield a bogus value).
    private def check_id(id : Entry::{{ enum_type.id }}) : Nil
      unless Entry::{{ enum_type.id }}::{{ first.id }} < id < Entry::{{ enum_type.id }}::{{ enum_type.id }}_end_
        raise Error.new "Invalid {{ enum_type.id }} option #{id}"
      end
    end
  {% end %}

  # Gets the value of Boolean option _id_.
  def get?(id : Entry::Boolean)
    check_id id
    LibUnibilium.get_bool(self, id) != 0
  end

  # Gets the value of Numeric option _id_.
  def get?(id : Entry::Numeric)
    check_id id
    LibUnibilium.get_num(self, id)
  end

  # Gets the value of String option _id_.
  def get?(id : Entry::String)
    check_id id
    v = LibUnibilium.get_str(self, id)
    v.null? ? nil : v
  end

  def get?(name : String)
    @extensions.get? name
  end

  # `get` is the raising counterpart of `get?`: absence is an error here.
  #
  # A Boolean capability has no "absent" encoding distinct from `false`
  # (libunibilium returns 0 for both), so this never raises and is identical
  # to `get?`; it exists so that every `Entry` type has both forms.
  def get(id : Entry::Boolean)
    get?(id)
  end

  def get(id : Entry::Numeric)
    # `get?(Entry::Numeric)` returns the raw C int, which is never nil;
    # libunibilium encodes "not present" as a negative value (-1/-2), so a
    # `.not_nil!` here would be a no-op. Check the sentinel explicitly.
    v = get?(id)
    raise Error.new "Numeric capability #{id} not present" if v < 0
    v
  end

  def get(id : Entry::String)
    get?(id).not_nil! # ameba:disable Lint/NotNil
  end

  # Retains the String backing each set string capability, keyed by id.
  #
  # `unibi_set_str` stores the pointer without copying, so the `String` must
  # stay reachable or `#get` would read freed memory. Keying by id lets a later
  # overwrite release the previous value.
  @save_strings : Hash(Entry::String, String)?

  # Sets an option (Boolean, Numeric or String) identified by _id_ to _value_.
  def set(id, value)
    case id
    when Entry::Boolean
      check_id id
      LibUnibilium.set_bool(self, id, value ? 1 : 0)
    when Entry::String
      check_id id
      (@save_strings ||= {} of Entry::String => String)[id] = value
      LibUnibilium.set_str(self, id, value)
    when Entry::Numeric
      check_id id
      LibUnibilium.set_num(self, id, value)
    else
      raise ArgumentError.new "Unsupported id type #{id.class}"
    end
  end

  # Sets the extended capability named _name_ to _value_, for symmetry with
  # `#get?(name : String)`.
  def set(name : String, value)
    @extensions.set name, value
  end

  {% for raw_type, enum_type in {:bool => :Boolean, :num => :Numeric, :str => :String} %}
		# Gets the full name for the {{ enum_type.id }} option _id_.
		#
		# Raises for an out-of-range id (e.g. the enum's `_begin`/`_end_` sentinels).
		def name_for(id : Entry::{{ enum_type.id }})
			check_id id
			Unibilium.string_or_raise(LibUnibilium.{{ raw_type.id }}_get_name(id)) { "No name for {{ enum_type.id }} option #{id}" }
		end

		# Gets the short name for the {{ enum_type.id }} option _id_.
		#
		# As with `#name_for`, raises for an out-of-range id.
		def short_name_for(id : Entry::{{ enum_type.id }})
			check_id id
			Unibilium.string_or_raise(LibUnibilium.{{ raw_type.id }}_get_short_name(id)) { "No short name for {{ enum_type.id }} option #{id}" }
		end
	{% end %}

  # Converts the caller's *args* into libunibilium parameter `Var`s, writing
  # each into the parameter vector at *params*.
  #
  # *params* is a raw pointer rather than the `StaticArray` itself: a
  # `StaticArray` is passed by value, so handing it over would fill a throwaway
  # copy. Writing through the pointer mutates the caller's stack-allocated
  # vector in place, with no extra copy.
  private def set_params(params : Pointer(LibUnibilium::Var), args) : Nil
    # libunibilium's parameter vector is exactly nine slots wide (%p1..%p9), and
    # callers stack-allocate a matching `StaticArray(Var, 9)` whose raw pointer
    # is passed here. Each arg is written with no bounds check, so more than
    # nine arguments would scribble past the array and corrupt the stack.
    # Reject an over-long list with a clear error instead.
    if args.size > 9
      raise ArgumentError.new "Too many format parameters: at most 9 are supported (%p1..%p9), got #{args.size}"
    end

    args.each_with_index do |v, i|
      params[i] = case v
                  in Int
                    LibUnibilium.var_from_num v
                  in String
                    LibUnibilium.var_from_str v.to_unsafe
                  end
    end
  end

  # Formats string into `Bytes` and returns it.
  #
  # Allocates a fresh `Bytes` buffer on every call (it has to, since it returns
  # the result). In allocation-sensitive hot loops (e.g. per-cell rendering),
  # prefer `#format`, which writes straight to an `IO` with no heap allocation.
  def run(format, *args)
    run_slice(format, *args, &.dup)
  end

  # Like `#run`, but returns a `String`, built directly from the output without
  # an intermediate `Bytes`. Used by `ValueMethods`.
  protected def run_string(format, *args) : String
    run_slice(format, *args) { |slice| String.new slice }
  end

  # Formats string and yields the output as a slice.
  #
  # The slice may point into this method's stack frame, so the block must copy
  # whatever it wants to keep.
  private def run_slice(format, *args, &)
    # `unibi_run` evaluates the format against this parameter vector *in place*:
    # operators such as %i (increments the first two parameters) mutate the
    # array, and even a too-small buffer is fully evaluated before the required
    # length is reported. Each attempt below must start from a pristine copy of
    # the parameters; reusing the array after a failed (too-small) call would
    # re-run %i on already-incremented values and produce corrupt output.
    base = StaticArray(LibUnibilium::Var, 9).new LibUnibilium::Var.new

    set_params(base.to_unsafe, args)

    # Terminfo sequences are almost always short (cursor moves, colors,
    # attributes), so format first into a stack buffer: in a typical call the
    # only heap allocation is the caller's exact-length copy of the output.
    #
    # Value copy: `unibi_run` mutates `param` in place (e.g. %i increments the
    # first parameters), so each attempt works on a fresh copy, leaving `base`
    # pristine for the (rare) grow retry.
    stack = uninitialized UInt8[256]
    param = base
    len = LibUnibilium.run(format, param, stack.to_unsafe, stack.size)
    if len == LibC::SizeT::MAX
      raise Error.new "Cannot format string."
    elsif len <= stack.size
      yield stack.to_unsafe.to_slice(len)
    else
      # Rare: output larger than the stack buffer. Allocate exactly the
      # required size and re-run from a pristine parameter copy (the first
      # attempt above already mutated `param`).
      buffer = Bytes.new len
      param = base
      len = LibUnibilium.run(format, param, buffer, buffer.size)
      raise Error.new "Cannot format string." if len == LibC::SizeT::MAX
      yield buffer[0, len]
    end
  end

  # Formats string and writes directly to IO.
  #
  # Unlike `#run`, allocates no heap buffer per call; preferred for
  # allocation-sensitive hot loops.
  # *fmt* may be a `String` or the raw `LibC::Char*` returned by `#get`, as
  # with `#run`.
  def format(io : IO, fmt, *args)
    var_dyn = StaticArray(LibUnibilium::Var, 26).new LibUnibilium::Var.new
    var_static = StaticArray(LibUnibilium::Var, 26).new LibUnibilium::Var.new
    param = StaticArray(LibUnibilium::Var, 9).new LibUnibilium::Var.new

    set_params(param.to_unsafe, args)

    ctx = Box(IO).box io

    LibUnibilium.format(var_dyn, var_static, fmt, param, ->Unibilium.out_callback(Void*, UInt8*, LibC::SizeT), ctx, nil, nil)
  end

  # Output callback handed to `unibi_format`: unboxes the target `IO` from
  # *ctx* and writes the produced bytes to it. Must not capture anything, since
  # it's passed to C as a bare function pointer.
  protected def self.out_callback(ctx : Void*, buf : UInt8*, size : LibC::SizeT) : Nil
    io = Box(IO).unbox ctx
    io.write buf.to_slice size
  end

  # Returns the underlying Unibilium database pointer.
  def to_unsafe
    @term
  end

  class Error < Exception
  end
end

require "./extensions"

require "./entry_methods"
require "./value_methods"
require "./output_methods"
