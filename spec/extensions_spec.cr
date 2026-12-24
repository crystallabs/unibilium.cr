require "./spec_helper"

def get_dummy_extension
  term = Unibilium.dummy
  Unibilium::Extensions.new(term.to_unsafe)
end

describe Unibilium::Extensions do
  it "add & get & delete new bool capability" do
    ext = get_dummy_extension
    ext.add("my_bool_cap", true)
    ext.get_bool("my_bool_cap").should be_true
    ext.delete("my_bool_cap")
  end

  it "add & get & delete new num capability" do
    ext = get_dummy_extension
    ext.add("my_num_cap", 42)
    ext.get_num("my_num_cap").should eq 42
    ext.delete("my_num_cap")
  end

  it "add & get & delete new str capability" do
    ext = get_dummy_extension
    ext.add("my_str_cap", "value")
    String.new(ext.get_str("my_str_cap")).should eq "value"
    ext.delete("my_str_cap")
  end

  it "retains extension string values across a GC" do
    ext = get_dummy_extension
    # unibi stores the value pointer without copying, so the binding must keep
    # the String alive. Use interpolated (heap-allocated, non-interned) strings
    # and force a collection to ensure they are not read back as freed memory.
    ext.add("added", "added-value")
    ext.set("set", "set-value")
    GC.collect
    String.new(ext.get_str("added")).should eq "added-value"
    String.new(ext.get_str("set")).should eq "set-value"
  end

  it "keeps later same-type extensions valid after a delete" do
    ext = get_dummy_extension
    # unibi shifts down the indices of later same-type extensions on delete, so
    # the cached ids must be fixed up; deleting the first one must leave the
    # remaining ones addressable by name.
    ext.add("a", "va")
    ext.add("b", "vb")
    ext.add("c", "vc")

    ext.delete("a")

    String.new(ext.get_str("b")).should eq "vb"
    String.new(ext.get_str("c")).should eq "vc"
  end

  it "has a type-dispatched get?" do
    ext = get_dummy_extension
    ext.add("b", true)
    ext.add("n", 7)
    ext.add("s", "v")

    ext.get?("b").should be_true
    ext.get?("n").should eq 7
    s = ext.get?("s")
    s.is_a?(Pointer(UInt8)).should be_true
    if s.is_a?(Pointer(UInt8))
      String.new(s).should eq "v"
    end
    ext.get?("missing").should be_nil
  end

  it "allow later modification" do
    ext = get_dummy_extension

    ext.add("my_bool_cap", false)
    ext.get_bool("my_bool_cap").should be_false
    ext.set("my_bool_cap", false)
    ext.get_bool("my_bool_cap").should be_false
    ext.set("my_bool_cap", true)
    ext.get_bool("my_bool_cap").should be_true

    ext.add("my_num_cap", 10)
    ext.get_num("my_num_cap").should eq 10
    ext.set("my_num_cap", 0)
    ext.get_num("my_num_cap").should eq 0
    ext.set("my_num_cap", 20)
    ext.get_num("my_num_cap").should eq 20

    ext.add("my_str_cap", "old value")
    String.new(ext.get_str("my_str_cap")).should eq "old value"
    ext.set("my_str_cap", "value")
    String.new(ext.get_str("my_str_cap")).should eq "value"
    ext.set("my_str_cap", "new value")
    String.new(ext.get_str("my_str_cap")).should eq "new value"
  end

  it "auto-adds on first-time set" do
    ext = get_dummy_extension
    ext.set("my_bool_cap", true)
    ext.get_bool("my_bool_cap").should be_true
    ext.delete("my_bool_cap")
  end

  it "raises on bad type" do
    ext = get_dummy_extension
    ext.add("my_bool_cap", true)

    expect_raises ArgumentError do
      ext.set("my_bool_cap", 42)
    end
  end

  it "can be renamed" do
    ext = get_dummy_extension
    ext.add("first", 2)
    ext.rename("first", "second")

    ext.get_num("second").should eq 2
  end

  it "refuses to rename onto an existing capability name" do
    ext = get_dummy_extension
    ext.add("first", 1)
    ext.add("second", 2)

    # Renaming "first" onto the already-present "second" would create two
    # same-named extensions in the terminfo and drop "second" from the index;
    # it must be rejected, leaving both capabilities intact.
    expect_raises Unibilium::Error do
      ext.rename("first", "second")
    end

    ext.get_num("first").should eq 1
    ext.get_num("second").should eq 2
  end

  it "keeps surviving string extensions valid after deleting one (across a GC)" do
    ext = get_dummy_extension
    # `delete` now drops the deleted extension's retained backing String from
    # the name->value map. Forcing a collection must not disturb the values of
    # the extensions that remain (their Strings are still retained by name).
    ext.add("a", "a-value")
    ext.add("b", "b-value")
    ext.add("c", "c-value")

    ext.delete("b")
    GC.collect

    String.new(ext.get_str("a")).should eq "a-value"
    String.new(ext.get_str("c")).should eq "c-value"
    ext.has?("b").should be_false
  end

  it "retains a renamed string extension's value, including a later overwrite (across a GC)" do
    ext = get_dummy_extension
    # `rename` re-keys the retained backing String to the new name. unibi keeps
    # the same value pointer, so the value must survive the rename and a GC...
    ext.add("old", "orig-value")
    ext.rename("old", "new")
    GC.collect
    String.new(ext.get_str("new")).should eq "orig-value"

    # ...and overwriting via the new name must still work (and release the
    # previous value via the keyed-by-name map).
    ext.set("new", "fresh-value")
    GC.collect
    String.new(ext.get_str("new")).should eq "fresh-value"
  end

  it "does not keep a pointer to the destroyed database" do
    term = Unibilium.dummy
    term.extensions.add("cap", 1)
    term.destroy
    term.extensions.to_unsafe.null?.should be_true
  end

  it "raises for an out-of-range name index" do
    ext = get_dummy_extension
    ext.add("cap", 1)
    ext.get_num_name(0).should eq "cap"
    expect_raises(Unibilium::Error) { ext.get_num_name(1) }
    expect_raises(Unibilium::Error) { ext.get_num_name(-1) }
    expect_raises(Unibilium::Error) { ext.get_bool_name(0) }
    expect_raises(Unibilium::Error) { ext.get_str_name(0) }
  end

  it "does not add twice" do
    ext = get_dummy_extension
    ext.add("my_cap", 0).should be_true
    ext.add("my_cap", -42).should be_false

    ext.rename("my_cap", "my_new_cap")
    ext.add("my_new_cap", true).should be_false
  end

  it "has a working has?" do
    ext = get_dummy_extension
    ext.add("my_bool_cap", true)
    ext.has?("my_bool_cap").should be_true
    ext.["my_bool_cap"].class.should eq Unibilium::Extensions::CapabilityExtension
    ext.["my_bool_cap"]?.class.should eq Unibilium::Extensions::CapabilityExtension

    ext.has?("my_non_cap").should be_false
    expect_raises KeyError do
      ext["my_bool_cap2"].class.should eq Unibilium::Extensions::CapabilityExtension
    end
    ext["my_bool_cap2"]?.should be_nil
  end

  it "get ids with empty values" do
    ext = get_dummy_extension

    expect_raises(Exception) do
      ext.get_bool("1")
    end

    ext.get_bool?("1").should be_nil
  end

  it "has working get, get_bool and get_bool? methods" do
    ext = get_dummy_extension
    ext.add("bool", true)

    ext.get_bool("bool").should be_true
    ext.get_bool("bool").should be_true
    ext.get_bool?("bool").should be_true
    ext.get_bool?("bool").should be_true
    ext.get_bool?("bool2").should be_nil
    ext.get_bool?("bool2").should be_nil
    expect_raises(Exception) do
      ext.get_bool("bool2")
    end
    expect_raises(Exception) do
      ext.get_bool("bool2")
    end
  end

  it "has working get, get_num and get_num? methods" do
    ext = get_dummy_extension
    ext.add("num", 1)

    ext.get_num("num").should eq 1
    ext.get_num("num").should eq 1
    ext.get_num?("num").should eq 1
    ext.get_num?("num").should eq 1
    ext.get_num?("num2").should be_nil
    ext.get_num?("num2").should be_nil
    expect_raises(Exception) do
      ext.get_num("num2")
    end
    expect_raises(Exception) do
      ext.get_num("num2")
    end
  end

  it "has working get, get_str and get_str? methods" do
    ext = get_dummy_extension
    ext.add("str", "test")

    String.new(ext.get_str("str").unsafe_as Pointer(UInt8)).should eq "test"
    String.new(ext.get_str("str")).should eq "test"
    String.new(ext.get_str?("str").unsafe_as Pointer(UInt8)).should eq "test"
    String.new(ext.get_str?("str").not_nil!).should eq "test"
    ext.get_str?("str2").should be_nil
    ext.get_str?("str2").should be_nil
    expect_raises(Exception) do
      ext.get_str("str2")
    end
    expect_raises(Exception) do
      ext.get_str("str2")
    end
  end
end
