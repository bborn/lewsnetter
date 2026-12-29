# Replaces one object's method for the length of a block.
module SwapsMethods
  def swapping(receiver, name, implementation)
    owned = receiver.singleton_methods(false).include?(name)
    original = receiver.method(name)
    receiver.define_singleton_method(name, &implementation)
    yield
  ensure
    receiver.singleton_class.remove_method(name)
    receiver.define_singleton_method(name, original) if owned
  end
end
