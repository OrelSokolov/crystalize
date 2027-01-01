# frozen_string_literal: true

module Crystalize
  # A very small type inference pass over the Ruby AST, walking the tree in
  # source order (so local variable reads see all assignments made before
  # them, matching Crystal's variable-typing rules closely enough for
  # rewrites). It records, per node:
  #
  #   @t[node]          a type union: base symbols plus ArrayT/HashT/ProcT
  #   @hash_new         lvasgn nodes whose value is Hash.new(default)
  #   @arr_typed        empty array literal nodes, merged by later `<<`
  #   @hash_unknown_read  send(:[]) nodes reading a key absent from a literal
  #   @proc_info_map    lambda/proc blocks with inferred parameter types
  #
  # Base symbols: :int :float :string :bool :nil :symbol :char :unknown
  class Inference
    class ArrayT < Struct.new(:elem); end
    class HashT < Struct.new(:keys, :values, :key_types, :default, :literal); end
    class ProcT < Struct.new(:params, :ret); end
    # A class instance of a known constant path (Diff::LCS::Change).
    class InstanceT < Struct.new(:path); end
    # An element of a recursive (linked) array: carries the ArrayT.
    class LinkT < Struct.new(:at); end

    attr_reader :hash_new, :arr_typed, :hash_unknown_read, :proc_info_map, :hash_empty, :hash_defproc, :ivars, :class_super, :ivars_by_class, :masgn_ivar_order

    # A "tuple" method: every return expression is a same-arity (>= 2)
    # array literal and every call site destructures it via `a, b = m()`.
    # Its return array literals emit as Crystal tuple literals {a, b} so
    # each masgn target gets the positional type instead of the union.
    def tuple_array?(node)
      @tuple_arrays.key?(node)
    end

    # Arity of a tuple-returning method (nil when not one).
    def tuple_arity(method_name)
      @tuple_defs[method_name.to_s]
    end

    # Types asserted by an `@x.is_a?(K)` raise-guard for the ivar a
    # splat initialize assigns at the given parameter index (nil when
    # no guard narrows it).
    def masgn_ivar_param_guard(class_name, index)
      ivar = @masgn_ivar_order.fetch(class_name, {}).key(index)
      guard = ivar && @ivar_guards[ivar]
      return nil unless guard
      real = guard - %i[unknown]
      real.empty? ? nil : real
    end

    # The `expr.is_a?(K)` node mirrored by `v = expr.is_a?(K)`: inlining
    # it into conditions lets Crystal narrow the branches.
    def is_a_predicate(var_name)
      @is_a_preds[var_name.to_s]
    end

    # The mirrored predicate for an if/ternary condition lvar node.
    def cond_pred(cond_node)
      @cond_preds[cond_node]
    end

    # True when the ArrayT was declared as an empty literal `[]` (the
    # `[] of T` annotation matches the inference's elem union, so a
    # nil element really is nilable in Crystal). Map/times-generated
    # arrays keep Crystal's own type and must not be nil-filled.
    def empty_declared?(at)
      @arr_typed.values.any? { |x| x.equal?(at) }
    end

    # True, когда переменная с таким именем где-то получает []=:
    # гетерогенный массив, присваиваемый ей, маршрутизируется в
    # Ruby::V2::DynArray (авто-расширение Ruby с nil невыразимо
    # union'ом Crystal — в Array(Int32 | String) нельзя запушить nil).
    def oob_write_name?(name)
      @oob_write_names.include?(name.to_s)
    end

    # Гетерогенный массив: два и более члена-элемента из разных
    # семейств. Численное семейство (Int32/Int64/Float64) — «однородное»
    # для Crystal (union там работает); Symbol в Crystal нет — исключаем
    # из маршрутизации.
    def hetero_array?(at)
      elems = at.elem - [:unknown, :nil]
      return false if elems.size < 2
      return false if elems.all? { |e| %i[int int64 float].include?(e) }
      return false if elems.include?(:symbol)
      true
    end

    # Pre-pass: имена получателей вызовов []= (lvar/ivar) — решение о
    # маршрутизации принимается при эмиссии присваивания, которое в
    # порядке кода идёт раньше самого []=.
    def collect_oob_write_names(asts)
      asts.each { |a| collect_oob_write_names_in(a) }
    end

    def collect_oob_write_names_in(node)
      return unless node.respond_to?(:type)
      if node.type == :send && node.children[1] == :[]=
        recv = node.children[0]
        if recv && %i[lvar ivar gvar cvar].include?(recv.type)
          @oob_write_names << recv.children[0].to_s
        end
      end
      node.children.each { |c| collect_oob_write_names_in(c) }
    end

    # The def a method call on an instance of `path` resolves to:
    # the owner class's own def, else its ancestors' (name collisions
    # across namespaces are a known limitation).
    def def_for_instance(path, meth)
      c = path.split("::").last
      seen = []
      while c && !seen.include?(c)
        seen << c
        d = @defs_by_class[c][meth.to_s]
        return d if d
        c = @class_super[c]
      end
      nil
    end

    # True when more than one class pushes into the ivar's ArrayT: the
    # superclass-element union is then legitimate (a subclass shares
    # the ivar), not a collapse candidate.
    def arr_multi_pusher?(at)
      (@arr_pushers[at] || []).uniq.size > 1
    end

    # True when a push delivered an exact single instance (a real X,
    # not a def-return union): the elem's superclass members are real
    # too, so collapsing to the derived class would be wrong.
    def arr_exact_instance_push?(at)
      @arr_exact_inst.key?(at)
    end

    # Accepts one AST or a list (project mode: all files share one
    # inference run, so call sites in one file refine parameters in
    # another).
    def initialize(asts)
      asts = [asts] unless asts.is_a?(Array)
      @t = {}.compare_by_identity
      @scopes = [{}]
      @ivars = {} # ivar name => union of assigned types (flat, project-wide)
      @ivars_by_class = Hash.new { |h, k| h[k] = {} } # class name => {ivar => union}
      @masgn_ivar_order = Hash.new { |h, k| h[k] = {} } # class => {ivar => masgn index}
      @recursive_arrays = {}.compare_by_identity # ArrayT => [pos types from write literal]
      @class_stack = []
      @defs_stack = [] # true = inside `def self.x`, false = instance def
      @class_super = {}
      @init_calls = Hash.new { |h, k| h[k] = Hash.new { |hh, kk| hh[kk] = [] } }
      @defs = {}
      @defs_all = {} # method name => [def nodes] (every def, for ** forwarding resolution)
      @self_defs_by_class = Hash.new { |h, k| h[k] = {} } # class name => {method => def self.m node}
      @kwargs_defs = {}.compare_by_identity # def node => { kwrest:, keys: [], defaults: {} }
      @kwargs_methods = {}  # method name => true
      # **opts kwargs-forwarding classification (computed once after the
      # passes; @kwargs_defs is rebuilt per pass, these are not):
      @kwargs_expand = {}.compare_by_identity # def node => {params:, forward:, reads:, refuse:}
      @kwrest_forward = {}.compare_by_identity # forward hash node => [target key names]
      @kwrest_reads = {}.compare_by_identity # opts-read send node => parameter key
      @proc_calls = Hash.new { |h, k| h[k] = [] } # var name => [ [union|nil, ...] ]
      @call_evidence = Hash.new { |h, k| h[k] = [] } # method name => [ [union|nil, ...] ]
      @module_functions = [] # method names given to module_function
      @def_ret_cache = {}.compare_by_identity # def node => return union
      @value_block_methods = {} # method name => true (block used as value)
      @methods_owners = Hash.new { |h, k| h[k] = [] } # method name => [class names]
      @class_full_names = {} # terminal class name => full const path
      @factory_methods = {} # method name => true (X.new rescue X)
      @dispatch_classes = [] # full paths: X.new rescue X pattern unions
      @alias_renames = {} # new method name => old method name
      @pending_proc_name = nil
      @masgn_rhs = {}.compare_by_identity # send node => masgn target count
      @send_sites = Hash.new { |h, k| h[k] = [] } # method name => [send nodes]
      @tuple_arrays = {}.compare_by_identity # array node => true (emit as tuple)
      @tuple_defs = {} # method name => tuple arity
      @tuple_pos = {} # method name => per-position return types
      @const_class_types = {} # const name => types for `K = <literal>.class`
      @ivar_guards = {} # ivar name => union from is_a? guards
      @is_a_preds = {} # walk-time: current def's `v = expr.is_a?(K)` mirrors
      @cond_preds = {}.compare_by_identity # cond lvar node => mirrored pred node
      @arr_pushers = {}.compare_by_identity # ivar ArrayT => [pushing class names]
      @arr_exact_inst = {}.compare_by_identity # ivar ArrayT => true (an exact single-InstanceT push)
      @defs_by_class = Hash.new { |h, k| h[k] = {} } # class name => {method => def node}
      @hash_new = {}.compare_by_identity
      @hash_defproc = {}.compare_by_identity # Hash.new { |h, k| ... } blocks
      @arr_typed = {}.compare_by_identity
      @hash_empty = {}.compare_by_identity
      @hash_unknown_read = {}.compare_by_identity
      @proc_info_map = {}.compare_by_identity
      @block_calls = {}.compare_by_identity # call node => has a block attached
      @current_def = nil
      @returns = []
      @oob_write_names = [] # имена переменных, получающих []=
      pre_scan_defs_and_calls(asts)
      collect_oob_write_names(asts)
      # Multiple passes: argument types discovered in one pass refine the
      # parameter types of the next, so types propagate through call chains
      # (driver -> similarity -> word_letter_pairs -> hash keys).
      8.times do
        @t = {}.compare_by_identity
        @scopes = [{}]
        @ivars = {}
        @class_stack = []
        @defs_stack = []
        @class_super = {}
        @kwargs_defs = {}.compare_by_identity
        @kwargs_methods = {}
        @hash_new = {}.compare_by_identity
        @hash_defproc = {}.compare_by_identity
        @hash_unknown_read = {}.compare_by_identity
        @proc_info_map = {}.compare_by_identity
        @current_def = nil
        @returns = []
        asts.each do |ast|
          @scopes = [{}] # each file has its own top-level scope
          @current_def = nil
          @returns = []
          walk(ast)
        end
        # keep the def return types for the next pass (defs may be
        # walked after their call sites in source order)
        @defs.each do |mname, dnode|
          @def_ret_cache[dnode] = @t[dnode] if @t[dnode]
        end
      end
      # Post-pass: **opts defs that forward kwargs get an expanded
      # signature (union of the targets' kwargs keys plus the keys they
      # read); the emitter consumes the classification per def.
      classify_kwargs_forwarding
    end

    def pre_scan_defs_and_calls(asts)
      asts.each { |ast| pre_scan(ast) }
    end

    def type(node)
      @t[node] || [:unknown]
    end

    def nilable?(node)
      type(node).include?(:nil)
    end

    # Union of literal argument types seen at ClassName.new / super call
    # sites for the given initialize parameter. nil when unknown.
    def init_param_evidence(class_name, index)
      @init_calls[class_name][index]
    end

    # Arity of the (single) known call signature for a class constructor:
    # the count of argument slots seen at Class.new sites.
    def init_arity(class_name)
      sites = @init_calls[class_name]
      return nil if sites.empty?
      sizes = sites.map { |i, _| i + 1 }
      sizes.uniq.size == 1 ? sizes.first : nil
    end

    def kwargs_method?(method_name)
      @kwargs_methods.key?(method_name.to_s)
    end

    def module_function?(method_name)
      @module_functions.include?(method_name.to_s)
    end

    # True when the method's &block is used as a value (called or
    # nil-checked) -- it becomes a positional Proc param in Crystal.
    def value_block_method?(method_name)
      @value_block_methods.key?(method_name.to_s)
    end

    # alias_method new_name, old_name: call sites of new_name route to
    # old_name (Crystal cannot define uppercase method names).
    def alias_target(method_name)
      @alias_renames[method_name]
    end

    # Classes in an instance-or-class dispatch union (X.new rescue X):
    # need class-level stubs for their instance methods.
    def dispatch_class?(full_path)
      @dispatch_classes.include?(full_path)
    end

    # A recursive array (linked structure stored in nested arrays):
    # returns the positional element types from the write literal.
    def recursive_array_elem(at)
      @recursive_arrays[at]
    end

    # The written literal references the array's own (recorded) elements.
    def shares_member?(a, b)
      a_members = Array(a).select { |t| t.is_a?(ArrayT) }
      b_members = Array(b).select { |t| t.is_a?(ArrayT) }
      a_members.any? { |x| b_members.any? { |y| x.equal?(y) } }
    end

    def elem_has_identity?(elem, target, seen = [])
      return false if seen.include?(elem.object_id)
      seen = seen + [elem.object_id]
      Array(elem).each do |t|
        return true if t.equal?(target)
        if t.is_a?(ArrayT)
          return true if t.equal?(target)
          return true if elem_has_identity?(t.elem, target, seen)
        end
      end
      false
    end

    # True when the given call node has a block attached (block-less
    # Enumerator-returning calls are rewritten).
    def has_block?(call_node)
      @block_calls.key?(call_node)
    end

    # Dissolved **opts parameters: [key, default-node-or-nil] pairs.
    # Expanded (kwargs-forwarding) defs take their parameters from
    # kwargs_expand instead, so the dissolution list stays empty.
    def kwargs_params(def_node)
      return [] if @kwargs_expand.key?(def_node)
      info = @kwargs_defs[def_node]
      return [] unless info
      info[:keys].map { |k| [k, info[:defaults][k]] }
    end

    # kwargs-forwarding classification for a def (nil when the def does
    # not forward **opts): {params:, forward:, reads:, refuse:}.
    def kwargs_expand(def_node)
      @kwargs_expand[def_node]
    end

    # Key names a forwarding call site passes to its target (nil when
    # the hash node is not a classified forwarding site).
    def kwrest_forward_keys(hash_node)
      @kwrest_forward[hash_node]
    end

    # Parameter key an opts-read node rewrites to (nil when the node is
    # not a recognized read of a **opts parameter).
    def kwrest_read(node)
      @kwrest_reads[node]
    end

    # Statements dropped by **opts dissolution (the `k = opts.fetch(:k, d)`
    # assignments that become named parameters with defaults).
    def drop_stmt?(node)
      @kwargs_defs.each_value do |info|
        drop = info[:defaults][:__drop]
        return true if drop && drop[node]
      end
      false
    end

    private

    # ---- pre pass: collect proc call evidence and lambda var names ----

    def pre_scan(node)
      return unless node.is_a?(Parser::AST::Node)

      # alias_method(:new_name, :old_name) pairs (for call rewriting).
      if node.type == :masgn
        rhs = node.children[1]
        if rhs && rhs.type == :array && rhs.children.size == 1 &&
           rhs.children[0].type == :splat
          rhs = rhs.children[0].children[0]
        end
        if rhs && rhs.type == :send
          @masgn_rhs[rhs] = node.children[0].children.size
        end
      end

      # `IntClass = 1.class`: a class-object constant used in is_a?
      # guards; its literal gives the guarded types.
      if node.type == :casgn && node.children[0].nil?
        value = node.children[2]
        if value && value.type == :send && value.children[1] == :class &&
           value.children[0] && %i[int float str true false sym].include?(value.children[0].type)
          base = case value.children[0].type
                 when :int then [:int, :int64]
                 when :float then [:float]
                 when :str then [:string]
                 when :true, :false then [:bool]
                 else [:symbol]
                 end
          @const_class_types[node.children[1].to_s] = base
        end
      end

      # alias_method(:new_name, :old_name) pairs (for call rewriting).
      if node.type == :send && node.children[0].nil? &&
         node.children[1] == :alias_method && node.children.size == 4 &&
         node.children[2].is_a?(Parser::AST::Node) && node.children[2].type == :sym &&
         node.children[3].is_a?(Parser::AST::Node) && node.children[3].type == :sym
        @alias_renames[node.children[2].children[0]] = node.children[3].children[0]
      elsif node.type == :alias
        @alias_renames[node.children[0]] = node.children[1]
      end

      if node.type == :def
        @defs[node.children[0].to_s] ||= node
        (@defs_all[node.children[0].to_s] ||= []) << node
      elsif node.type == :defs
        @defs[node.children[1].to_s] ||= node
        (@defs_all[node.children[1].to_s] ||= []) << node
      elsif node.type == :send
        recv, meth, *args = node.children
        @send_sites[meth.to_s] << node
        if meth == :call && recv && recv.type == :lvar
          unions = args.map { |a| literal_type(a) }
          @proc_calls[recv.children[0].to_s] << unions
        elsif meth == :module_function
          # module_function :m -> def self.m in Crystal
          args.each do |a|
            @module_functions << a.children[0].to_s if a.type == :sym
          end
        elsif meth != :new && !args.empty?
          # call-site evidence for user-defined method parameters
          @call_evidence[meth.to_s] << args.map { |a| literal_type(a) }
        end
      end
      node.children.each { |child| pre_scan(child) }
    end

    # ---- main walk ----

    def walk(node)
      return unless node.is_a?(Parser::AST::Node)

      case node.type
      when :class
        name_node, super_node, body = node.children
        cname = const_name(name_node)
        @class_full_names[cname] = const_path(name_node)
        @class_stack << cname
        @class_super[cname] = const_name(super_node) if super_node
        push_scope
        walk(body)
        pop_scope
        @class_stack.pop
        @t[node] = [:unknown]
      when :module
        name_node, body = node.children
        @class_stack << const_name(name_node)
        push_scope
        walk(body)
        pop_scope
        @class_stack.pop
        @t[node] = [:unknown]
      when :def
        walk_def(node)
      when :defs
        name, args_node, body = node.children[1], node.children[2], node.children[3]
        mname = name.to_s
        @defs[mname] ||= node
        cname = @class_stack.last
        if cname
          @methods_owners[mname] << cname unless @methods_owners[mname].include?(cname)
          @defs_by_class[cname][mname] = node
          @self_defs_by_class[cname][mname] = node
        end
        build_kwargs_info(node, mname, args_node)
        push_scope
        seed_args(args_node, mname)
        @defs_stack << true
        walk(body)
        @defs_stack.pop
        pop_scope
        @t[node] = body ? type(body) : [:nil]
      when :lvasgn
        name, value = *node
        @pending_proc_name = name.to_s
        walk(value)
        @pending_proc_name = nil
        assigned = value ? type(value) : [:unknown]
        # `v = x.is_a?(String)` mirrors the predicate: conditions on v
        # can re-test x.is_a?(String) inline so Crystal narrows.
        if value && value.type == :send && value.children[1] == :is_a?
          @is_a_preds[name.to_s] = value
        else
          @is_a_preds.delete(name.to_s)
        end        # An empty-array reassignment (`@hunk = []` after pushes, or
        # `x = []` for a var that already holds an array) keeps the
        # element type the variable already has.
        if value && value.type == :array && value.children.empty?
          existing = scope_get(name.to_s).find { |x| x.is_a?(ArrayT) }
          if existing
            at = ArrayT.new(existing.elem.dup)
            @arr_typed[value] = at
            assigned = [at]
          end
        end
        if hash_new_node?(value)
          ht = HashT.new([], [], [], type(value.children[2]), false)
          @hash_new[node] = ht
          assigned = [ht]
        end
        # Hash.new { |h, k| h[k] = [] }: memo hash with a default proc.
        if value && value.type == :block && (dht = @hash_defproc[value])
          @hash_new[node] = dht
          assigned = [dht]
        end
        scope_set(name.to_s, assigned)
        @t[node] = assigned
      when :lvar
        @t[node] = scope_get(node.children[0].to_s)
      when :masgn
        lhs, rhs = *node
        walk(rhs)
        rhs = rhs.children[0] if rhs && rhs.type == :array && rhs.children.size == 1 && rhs.children[0].type == :splat
        values = rhs.type == :array ? rhs.children : [rhs]
        if rhs && rhs.type == :splat && (cname = @class_stack.last) &&
           lhs.children.all? { |t| t.type == :ivasgn }
          # `@a, @b, @c = *args` inside a splat initialize: each target
          # types from the class's call-site evidence at its index,
          # falling back to its is_a? guards.
          lhs.children.each_with_index do |target, index|
            ev = @init_calls[cname][index]
            guard = @ivar_guards[target.children[0].to_s]
            vt = (Array(ev) | Array(guard)) - %i[unknown]
            vt = [:unknown] if vt.empty?
            record_masgn_assign(target, vt, index)
            scope_set(target.children[0].to_s, vt)
          end
          @t[node] = [:unknown]
        elsif rhs && rhs.type == :send && @tuple_defs[rhs.children[1].to_s] == lhs.children.size
          # Tuple-returning call: each target gets its own positional
          # type instead of the merged return union.
          pos = @tuple_pos[rhs.children[1].to_s] || []
          lhs.children.each_with_index do |target, index|
            vt = pos[index] || [:unknown]
            record_masgn_assign(target, vt, index)
            scope_set(target.children[0].to_s, vt)
          end
          @t[node] = union_all(pos)
        else
          lhs.children.zip(values).each_with_index do |(target, value), index|
            vt = value ? type(value) : [:unknown]
            record_masgn_assign(target, vt, index)
            scope_set(target.children[0].to_s, vt)
          end
          @t[node] = values.empty? ? [:unknown] : union_all(values.map { |v| v ? type(v) : [:unknown] })
        end
      when :ivasgn
        name = node.children[0].to_s
        walk(node.children[1])
        assigned = node.children[1] ? type(node.children[1]) : [:nil]
        # Same as locals: an empty-array reassignment keeps the
        # element type the ivar already accumulated. The lookup walks
        # the class chain (subclasses share inherited ivars), and the
        # found ArrayT is REUSED, not copied, so pushes accumulate in
        # one place and every `[] of` site sees the same elements.
        if node.children[1] && node.children[1].type == :array && node.children[1].children.empty?
          cname = @class_stack.last
          existing = nil
          c = cname
          while c && !existing
            list = @ivars_by_class[c][name]
            existing = list.find { |x| x.is_a?(ArrayT) } if list
            c = @class_super[c]
          end
          existing ||= (@ivars[name] || []).find { |x| x.is_a?(ArrayT) } unless cname
          if existing
            @arr_typed[node.children[1]] = existing
            assigned = [existing]
          end
        end
        @ivars[name] = union(@ivars[name] || [], assigned)
        cname = @class_stack.last
        @ivars_by_class[cname][name] = union(@ivars_by_class[cname][name] || [], assigned) if cname
        @t[node] = assigned
      when :ivar
        @t[node] = @ivars[node.children[0].to_s] || [:unknown]
      when :casgn
        walk(node.children[2])
        @t[node] = type(node.children[2])
      when :send
        recv, meth, *rest = node.children
        walk(recv) if recv
        rest.each { |a| walk(a) }
        @t[node] = send_type(node, recv, meth, rest)
        record_kwargs_keys(meth.to_s, rest) if kwargs_method?(meth) && !rest.empty? &&
                                               rest.last.type == :hash && recv.nil?
        # Factory call sites with class constants: those classes join the
        # instance-or-class dispatch union.
        if @factory_methods.key?(meth.to_s)
          rest.each do |a|
            if a.type == :const
              path = const_path(a)
              @dispatch_classes << path unless @dispatch_classes.include?(path)
            end
          end
        end
        # Walk-time call evidence: typed arguments refine the callee's
        # parameters in the next inference pass. Unions carrying
        # :unknown (e.g. a `yield` reassignment) still contribute
        # their known members.
        if @defs.key?(meth.to_s) && rest.any?
          arg_types = rest.map do |a|
            t = type(a)
            real = t - %i[unknown]
            real.empty? ? nil : real
          end
          @call_evidence[meth.to_s] << arg_types
        end
      when :csend
        recv, _meth, *rest = node.children
        walk(recv) if recv
        rest.each { |a| walk(a) }
        @t[node] = [:nil, :unknown]
      when :block
        walk_block(node)
      when :block_pass
        @t[node] = [:unknown]
      when :if
        cond, t, f = node.children
        record_cond_pred(cond)
        record_guard(cond, t, f)
        walk(cond)
        walk(t)
        walk(f)
        @t[node] = union(t ? type(t) : [:nil], f ? type(f) : [:nil])
      when :case
        subject = node.children[0]
        # case/when Class-const narrowing: inside `when SomeClass`, the
        # subject is an instance of that class.
        subj_name = subject && subject.type == :lvar ? subject.children[0].to_s : nil
        node.children.drop(1).each do |w|
          next unless w && w.type == :when
          conds = w.children[0...-1]
          body = w.children[-1]
          klass = conds.find { |c| c && c.type == :const }
          # Only user classes narrow; builtins (Array, String, ...) are
          # structural, not instance types.
          kpath = klass ? const_path(klass) : nil
          klass = nil if kpath && %w[Array Hash String Integer Float Symbol NilClass
                                      TrueClass FalseClass Object Struct Exception
                                      Comparable Enumerable Kernel Proc Range Regexp].include?(kpath)
          if subj_name && klass && body
            prev = @scopes.last[subj_name]
            @scopes.last[subj_name] = [InstanceT.new(const_path(klass))]
            walk(w)
            @scopes.last[subj_name] = prev
          else
            walk(w)
          end
        end
        walk(subject) if subject
        bodies = node.children.drop(1)
                        .map { |w| w && w.type == :when ? w.children.last : w }
                        .compact
        @t[node] = union_all(bodies.map { |b| type(b) })
      when :when
        node.children.each { |c| walk(c) }
        @t[node] = type(node.children.last)
      when :while, :until, :while_post, :until_post
        node.children.each { |c| walk(c) }
        @t[node] = [:nil]
      when :for
        node.children.each { |c| walk(c) }
        @t[node] = [:nil]
      when :begin, :kwbegin
        node.children.each { |c| walk(c) }
        @t[node] = node.children.empty? ? [:nil] : type(node.children.last)
      when :rescue
        parts = node.children.dup
        ensure_node = parts.last && parts.last.type == :ensure ? parts.pop : nil
        bodies = parts.select { |p| p && p.type != :resbody }
        resbodies = parts.select { |p| p && p.type == :resbody }
        parts.each { |p| walk(p) }
        all = bodies + resbodies.map { |r| r.children.last }
        @t[node] = union_all(all.compact.map { |b| type(b) })
      when :resbody
        node.children.each { |c| walk(c) }
        @t[node] = node.children[2] ? type(node.children[2]) : [:nil]
      when :ensure
        node.children.each { |c| walk(c) }
        @t[node] = node.children[0] ? type(node.children[0]) : [:nil]
      when :return
        value = node.children[0]
        walk(value)
        vt = value ? type(value) : [:nil]
        @returns << vt if @current_def
        @t[node] = vt
      when :super
        node.children.each { |a| walk(a) }
        record_init_call(@class_super[@class_stack.last], node.children)
        @t[node] = [:unknown]
      when :zsuper
        @t[node] = [:unknown]
      when :yield
        node.children.each { |a| walk(a) }
        @t[node] = [:unknown]
      when :and, :or
        walk(node.children[0])
        walk(node.children[1])
        # `x || Const` -- a class-valued default feeding a dispatch union.
        if node.type == :or && node.children[1] && node.children[1].type == :const
          path = const_path(node.children[1])
          @dispatch_classes << path unless @dispatch_classes.include?(path)
        end
        @t[node] = union(type(node.children[0]), type(node.children[1]))
      when :op_asgn
        lhs, _op, value = node.children
        walk(lhs)
        walk(value)
        if lhs.type == :send && lhs.children[1] == :[]
          ht = type(lhs.children[0]).find { |x| x.is_a?(HashT) }
          record_write(ht, lhs.children[2], type(value)) if ht
        end
        @t[node] = type(value)
      when :or_asgn, :and_asgn
        lhs, value = node.children
        walk(lhs)
        walk(value)
        if lhs.type == :send && lhs.children[1] == :[]
          ht = type(lhs.children[0]).find { |x| x.is_a?(HashT) }
          record_write(ht, lhs.children[2], type(value)) if ht
        end
        @t[node] = type(value)
      when :dstr, :dsym
        node.children.each { |c| walk(c) }
        @t[node] = [:string]
      when :array
        node.children.each { |c| walk(c) }
        if node.children.empty?
          # Reuse the ArrayT across passes: recursive-structure detection
          # needs the element types accumulated over iterations.
          at = (@arr_typed[node] ||= ArrayT.new([]))
          @t[node] = [at]
        else
          @t[node] = [ArrayT.new(union_all(node.children.map { |c| type(c) }))]
        end
      when :hash
        node.children.each { |c| walk(c) }
        if node.children.empty?
          # Empty hash literal (usually an options bag): type it from the
          # keys that get read/written later.
          ht = HashT.new([], [], [], nil, true)
          @hash_empty[node] = ht
          @t[node] = [ht]
        else
          keys = node.children.map { |p| literal_key(p.children[0]) }.compact
          key_types = union_all(node.children.map { |p| base_key_type(p.children[0]) })
          values = union_all(node.children.map { |p| type(p.children[1]) })
          @t[node] = [HashT.new(keys, values, key_types, nil, true)]
        end
      when :pair
        node.children.each { |c| walk(c) }
        @t[node] = [:unknown]
      when :int
        # Literals big enough to be emitted as _i64 type as Int64.
        @t[node] = node.children[0].abs >= 1_048_576 ? [:int64] : [:int]
      when :float
        @t[node] = [:float]
      when :str
        @t[node] = [:string]
      when :sym
        @t[node] = [:symbol]
      when :true, :false
        @t[node] = [:bool]
      when :nil
        @t[node] = [:nil]
      when :irange, :erange
        node.children.each { |c| walk(c) }
        @t[node] = [ArrayT.new(union(type(node.children[0]), type(node.children[1])))]
      when :nth_ref, :back_ref
        @t[node] = [:string]
      when :self, :cbase, :const, :arg, :optarg, :restarg, :kwarg, :kwoptarg,
           :kwrestarg, :blockarg, :args, :defined?, :sclass, :regexp, :xstr
        node.children.each { |c| walk(c) }
        @t[node] = [:unknown]
      else
        node.children.each { |c| walk(c) }
        @t[node] = [:unknown]
      end
    end

    def walk_def(node)
      name, args_node, body = node.children
      mname = name.to_s
      @defs[mname] ||= node
      cname = @class_stack.last
      if cname
        @methods_owners[mname] << cname unless @methods_owners[mname].include?(cname)
        # Per-class def map: instance-call resolution follows the
        # owner chain (subclasses override with different shapes).
        @defs_by_class[cname][mname] = node
      end
      @kwargs_methods[mname] = true if has_kw_args?(args_node)
      build_kwargs_info(node, mname, args_node)
      # &block used as a value (block[x] / block.call / if block):
      # Crystal blocks are mandatory, so this becomes positional.
      # `def f(cb); cb.new; rescue; cb; end` -- instance-or-class return.
      # The classes passed to f need class-level stubs for the union.
      if body && body.type == :rescue
        main = body.children[0]
        rb = body.children[1]
        if main && main.type == :send && main.children[1] == :new &&
           main.children[0] && main.children[0].type == :lvar &&
           rb && rb.children[2] && rb.children[2].type == :lvar &&
           rb.children[2].children[0] == main.children[0].children[0]
          @factory_methods[mname] = true
        end
      end
      block_arg = args_node.children.find { |a| a.type == :blockarg }
      if block_arg && body
        bname = block_arg.children[0].to_s
        @value_block_methods[mname] = true if block_used_as_value?(body, bname)
      end
      @t[node] = [:unknown] # provisional; set below after body walk

      push_scope
      seed_args(args_node, mname)
      prev_def = @current_def
      prev_returns = @returns
      prev_preds = @is_a_preds
      @current_def = node
      @returns = []
      @is_a_preds = {}
      @defs_stack << false
      walk(body)
      @t[node] = union_all(@returns + [body ? type(body) : [:nil]])
      @current_def = prev_def
      @returns = prev_returns
      @is_a_preds = prev_preds
      pop_scope
      @defs_stack.pop
      mark_tuple_def(node, mname)
    end

    def seed_args(args_node, mname = nil)
      args_node.children.each_with_index do |a, index|
        case a.type
        when :arg, :kwarg, :restarg, :kwrestarg, :blockarg
          t = [:unknown]
          if a.type == :arg && mname
            t = param_evidence(mname, index)
          end
          scope_set(a.children[0].to_s, t, local_only: true)
        when :optarg, :kwoptarg
          walk(a.children[1])
          scope_set(a.children[0].to_s, type(a.children[1]), local_only: true)
        end
      end
    end

    # Union of literal argument types at known call sites for one parameter.
    def param_evidence(mname, index)
      sites = @call_evidence[mname]
      unions = sites.map { |site| site[index] }.compact
      unions.empty? ? [:unknown] : union_all(unions)
    end

    def walk_block(node)
      call, args_node, body = node.children
      @block_calls[call] = true
      walk(call)

      recv = call.type == :send ? call.children[0] : nil
      rt = recv ? type(recv) : []
      ht = rt.find { |x| x.is_a?(HashT) }
      at = rt.find { |x| x.is_a?(ArrayT) }
      proc_literal = call.type == :send && call.children[0].nil? &&
                     %i[lambda proc].include?(call.children[1])
      param_unions = proc_literal ? proc_param_unions(@pending_proc_name, args_node) : nil

      push_scope
      special = special_block_params(call, args_node, rt, recv)
      if special
        special.each { |name, t| scope_set(name, t, local_only: true) }
      else
        args_node.children.each_with_index do |a, i|
          name = a.children[0].to_s
          if param_unions && !param_unions[i].empty?
            scope_set(name, param_unions[i], local_only: true)
          elsif ht
            scope_set(name, i.zero? ? hash_key_type(ht) : ht.values, local_only: true)
          elsif at
            scope_set(name, at.elem, local_only: true)
          elsif recv && range_node?(recv)
            scope_set(name, range_elem_type(recv), local_only: true)
          elsif recv && %i[int float].include?(recv.type)
            scope_set(name, [recv.type], local_only: true)
          else
            scope_set(name, [:unknown], local_only: true)
          end
        end
      end

      # Block params typed from the methods called on them in the body
      # (item.deleting? -> the only class defining deleting?): the
      # multipass resolves this once methods_owners is populated.
      unless hash_defproc_new?(call)
        args_node.children.each do |a|
          pname = a.children[0].to_s
          pt = scope_get(pname)
          next unless pt == [:unknown] || pt.include?(:unknown)
          owner = sole_owner_of_methods_called_on(pname, body)
          if owner
            scope_set(pname, [InstanceT.new(owner)], local_only: true)
            # re-type the body nodes referencing the param
            retype_var_nodes(body, pname)
          end
        end
      end

      # Hash.new { |h, k| ... }: the default-proc hash. The first block
      # parameter IS the hash under construction.
      if hash_defproc_new?(call)
        dht = HashT.new([], [], [], nil, false)
        @hash_defproc[node] = dht
        unless args_node.children.empty?
          scope_set(args_node.children[0].children[0].to_s, [dht], local_only: true)
        end
        walk(body)
        @t[node] = [dht]
        pop_scope
        return
      end

      walk(body)
      pop_scope

      if proc_literal
        pt = ProcT.new(param_unions, body ? type(body) : [:nil])
        @proc_info_map[node] = pt
        @t[node] = [pt]
      else
        @t[node] = body ? type(body) : [:nil]
        # Retro-type collection-transforming calls: the block body is now
        # walked, so map/select can get their result type.
        if call.type == :send && call.children[0] && !call.children[0].nil?
          meth = call.children[1]
          recv_t = type(call.children[0])
          at = recv_t.find { |x| x.is_a?(ArrayT) }
          if %i[map collect].include?(meth)
            # map always yields an Array of the block's results
            @t[call] = [ArrayT.new(type(node))]
            @t[node] = @t[call]
          elsif at && %i[select reject sort uniq reverse].include?(meth)
            @t[call] = [at]
            @t[node] = [at]
          end
        end
      end
    end

    # Block parameter typing for methods whose block signature differs from
    # "element of receiver": each_with_object, each_with_index.
    def special_block_params(call, args_node, rt, recv)
      return nil unless call.type == :send
      meth = call.children[1]
      names = args_node.children.map { |a| a.children[0].to_s }
      if meth == :each_with_object && call.children.size == 3 && names.size == 2
        at = rt.find { |x| x.is_a?(ArrayT) }
        elem = at ? at.elem : [:unknown]
        memo_t = type(call.children[2])
        [[names[0], elem], [names[1], memo_t]]
      elsif meth == :each_with_index && names.size == 2
        at = rt.find { |x| x.is_a?(ArrayT) }
        if at
          elem = at.elem
        elsif recv && %i[int float].include?(recv.type)
          elem = [recv.type]
        else
          elem = [:unknown]
        end
        [[names[0], elem], [names[1], [:int]]]
      end
    end

    def proc_param_unions(var_name, args_node)
      sites = var_name ? @proc_calls[var_name] : []
      count = args_node.children.size
      (0...count).map do |i|
        union_all(sites.map { |site| site[i] }.compact)
      end
    end

    def send_type(node, recv, meth, rest)
      if recv.nil?
        # Bare `new` inside `def self.x` constructs the enclosing class:
        # `def self.parse; new(...); end` returns InstanceT of it.
        if meth == :new && @defs_stack.last == true && @class_stack.last
          base = @class_stack[0..-2].join("::")
          full = base.empty? ? @class_stack.last : "#{base}::#{@class_stack.last}"
          record_init_call(@class_stack.last, rest)
          return [InstanceT.new(full)]
        end
        return case meth
               when :Integer then [:int]
               when :Float then [:float]
               when :lambda, :proc, :raise then [:unknown]
               else
                 d = @defs[meth.to_s]
                 nxt = d && @t[d]
                 nxt || (d && @def_ret_cache[d]) || [:unknown]
               end
      end

      rt = type(recv)
      case meth
      when :[]
        ht = rt.find { |x| x.is_a?(HashT) }
        return hash_read_type(node, ht, rest[0]) if ht
        at = rt.find { |x| x.is_a?(ArrayT) }
        if at
          # Mixed String-or-Array receivers (polymorphic sequences):
          # reads may come from the String side (1-char strings in
          # Ruby) and from past-the-end indexes (nil in Ruby).
          return union(at.elem, [:string, :nil]) if rt.include?(:string)
          return [LinkT.new(at)] if @recursive_arrays.key?(at)
          return at.elem
        end
        # String#[int] / String#[int, int] -> String in Ruby
        return [:string] if rt.include?(:string)
        [:unknown]
      when :[]=
        ht = rt.find { |x| x.is_a?(HashT) }
        if ht
          record_write(ht, rest[0], type(rest[-1]))
          return type(rest[-1])
        end
        at = rt.find { |x| x.is_a?(ArrayT) }
        if at
          # index writes record element types (vector[i] = v)
          at.elem = union(at.elem, type(rest[-1]))
          # Recursive structure detection: links[k] = [links[k-1], i, j]
          # -- the written array's elements reference this very array.
          vat = type(rest[-1]).find { |x| x.is_a?(ArrayT) }
          if vat && shares_member?(vat.elem, at.elem)
            # Positional element types from the write literal.
            @recursive_arrays[at] = rest[-1].children.map { |c| type(c) }
          end
          return type(rest[-1])
        end
        [:unknown]
      when :<<, :push, :unshift
        # Ivar receivers resolve their ArrayT through the class chain
        # (the flat @ivars union would accumulate into another,
        # unrelated class's same-named ivar). Track which classes push:
        # a shared ivar (subclass pushes too) keeps its legitimate
        # superclass-element union.
        at = nil
        if recv && recv.type == :ivar
          iname = recv.children[0].to_s
          c = @class_stack.last
          while c && !at
            list = @ivars_by_class[c][iname]
            at = list.find { |x| x.is_a?(ArrayT) } if list
            c = @class_super[c]
          end
          if at
            (@arr_pushers[at] ||= []) << @class_stack.last if @class_stack.last
          end
        end
        at ||= rt.find { |x| x.is_a?(ArrayT) }
        if at
          rest.each do |a|
            vt = type(a)
            # An exact single-instance push (a real X flowed in, not a
            # def-return union): blocks the subclass collapse.
            @arr_exact_inst[at] = true if vt.size == 1 && vt.first.is_a?(InstanceT)
            at.elem = union(at.elem, vt)
          end
          return [at]
        end
        [:unknown]
      when :concat
        # concat(xs): the receiver's elements gain xs' element types
        # (a non-array argument contributes its own type, e.g. chars).
        at = rt.find { |x| x.is_a?(ArrayT) }
        if at && rest[0]
          vt = type(rest[0])
          eat = vt.find { |x| x.is_a?(ArrayT) }
          at.elem = union(at.elem, eat ? eat.elem : vt)
          return [at]
        end
        [:unknown]
      when :call
        pt = rt.find { |x| x.is_a?(ProcT) }
        return pt.ret if pt
        [:unknown]
      when :new
        if recv.type == :const
          # Any const path (Shapes::Square.new) registers evidence for
          # the terminal class name.
          record_init_call(recv.children[1].to_s, rest)
          return [InstanceT.new(const_path(recv))]
        end
        # `x.class.new` on a known union: an empty instance of each
        # member (String -> String, Array(T) -> Array(T)).
        rt = type(recv)
        return rt if rt.any? { |t| t.is_a?(String) || t.is_a?(ArrayT) || t.is_a?(InstanceT) }
        [:unknown]
      when :class
        # x.class: each union member maps to its own class object; the
        # `.new`/`<<` reasoning above treats it as the member itself.
        type(recv)
      when :inspect, :to_s, :upcase, :downcase, :capitalize,
           :strip, :chomp, :join, :gsub, :sub
        [:string]
      when :split, :chars
        [ArrayT.new(meth == :chars ? [:char] : [:string])]
      when :flatten
        at = rt.find { |x| x.is_a?(ArrayT) }
        inner = at && at.elem.find { |x| x.is_a?(ArrayT) }
        return [inner] if inner
        return [at] if at
        [:unknown]
      when :sort, :uniq
        at = rt.find { |x| x.is_a?(ArrayT) }
        at ? [at] : [:unknown]
      when :reverse
        # String#reverse -> String; Array#reverse -> Array. (A dead
        # duplicate in the string list typed every reverse as String.)
        return [:string] if rt.include?(:string)
        at = rt.find { |x| x.is_a?(ArrayT) }
        at ? [at] : [:unknown]
      when :size, :length, :count, :sum, :first, :last, :max, :round, :to_i
        [:int]
      when :dup
        rt
      when :freeze, :to_str
        rt # pass-through: dropped at emission
      when :fetch
        ht = rt.find { |x| x.is_a?(HashT) }
        return union(ht.values, ht.default) if ht
        [:unknown]
      when :nil?, :empty?, :even?, :odd?, :zero?, :negative?, :positive?,
           :include?, :start_with?, :end_with?, :starts_with?, :ends_with?
        [:bool]
      else
        # Instance receivers resolve through the owner class chain:
        # `event.to_a` types as the def that event's class (or its
        # ancestor) defines -- overrides win over the first-seen def.
        inst = rt.find { |x| x.is_a?(InstanceT) }
        if inst && (d = def_for_instance(inst.path, meth))
          nxt = @t[d] || @def_ret_cache[d]
          return nxt if nxt && (nxt - [:unknown]).any?
        end
        # Const-receiver module/class calls resolve through the owning
        # class map (same-named self-methods in different classes must
        # not shadow each other), falling back to the first-seen def:
        # `Diff::LCS::Change.from_a(arr)` types as the def's return.
        if recv && recv.type == :const
          if (d = def_for_instance(const_path(recv), meth))
            nxt = @t[d] || @def_ret_cache[d]
            return nxt if nxt && (nxt - [:unknown]).any?
          end
          if (d = @defs[meth.to_s])
            nxt = @t[d] || @def_ret_cache[d]
            return nxt if nxt && (nxt - [:unknown]).any?
          end
        end
        if binary_arith?(meth, rest)
          arithmetic_type(meth, type(recv), rest[0] ? type(rest[0]) : [])
        else
          [:unknown]
        end
      end
    end

    def binary_arith?(meth, rest)
      (%i[+ - * / % ** < > <= >= == !=].include?(meth) && rest.size == 1)
    end

    def arithmetic_type(meth, left, right)
      return [:bool] if %i[< > <= >= == !=].include?(meth)
      if left == [:string] && (right == [:string] || right.empty?)
        return [:string]
      end
      if left.include?(:float) || right.include?(:float)
        return [:float]
      end
      ints = %i[int int64]
      return (left.include?(:int64) || right.include?(:int64)) ? [:int64] : [:int] if ints.any? { |t| left.include?(t) } && ints.any? { |t| right.include?(t) }
      [:unknown]
    end

    def hash_read_type(node, ht, key_node)
      k = literal_key(key_node)
      # reads record the key type too (for empty-literal typing)
      ht.key_types = union(ht.key_types, base_key_type(key_node)) if key_node
      if ht.literal
        if k && ht.keys.include?(k)
          ht.values
        else
          @hash_unknown_read[node] = true
          union(ht.values, [:nil])
        end
      else
        union(ht.values, ht.default)
      end
    end

    def record_write(ht, key_node, value_type)
      k = literal_key(key_node)
      ht.keys << k if k && !ht.keys.include?(k)
      ht.key_types = union(ht.key_types, base_key_type(key_node))
      ht.values = union(ht.values, value_type)
    end

    def record_init_call(class_name, args)
      return unless class_name
      args.each_with_index do |a, i|
        t = type(a)
        next unless t.size == 1 && t.first.is_a?(Symbol)
        @init_calls[class_name][i] |= t
      end
    end

    # Record kwargs keys seen at a call site, so a dissolved **opts def
    # learns which named parameters it needs.
    def record_kwargs_keys(mname, args)
      def_node = @defs[mname]
      info = def_node && @kwargs_defs[def_node]
      return unless info
      args.last.children.each do |pair|
        key = pair.children[0]
        next unless key && key.type == :sym
        k = key.children[0]
        info[:keys] << k unless info[:keys].include?(k)
      end
    end

    def literal_type(node)
      case node.type
      when :int
        node.children[0].abs >= 1_048_576 ? [:int64] : [:int]
      when :float then [:float]
      when :str, :dstr then [:string]
      when :sym then [:symbol]
      when :true, :false then [:bool]
      when :nil then [:nil]
      when :irange, :erange
        lo = literal_type(node.children[0])
        hi = literal_type(node.children[1])
        return nil unless lo && hi # lvar bounds: no literal evidence yet
        [ArrayT.new(union_all([lo, hi]))]
      when :array
        elems = node.children.map { |c| literal_type(c) }
        elems.compact.size == elems.size ? [ArrayT.new(union_all(elems))] : nil
      else
        nil
      end
    end

    def literal_key(node)
      case node.type
      when :sym, :str, :int
        node.children[0]
      else
        nil
      end
    end

    def base_key_type(node)
      case node.type
      when :sym then [:symbol]
      when :str then [:string]
      when :int then [:int]
      else
        type(node)
      end
    end

    def hash_key_type(ht)
      ht.key_types.empty? ? [:unknown] : ht.key_types
    end

    def range_node?(node)
      %i[range irange erange].include?(node.type)
    end

    def range_elem_type(node)
      union(type(node.children[0]), type(node.children[1]))
    end

    # All method names called on `var_name` inside `body`.
    def methods_called_on(node, var_name, acc = [])
      return acc unless node.is_a?(Parser::AST::Node)
      if node.type == :send && node.children[0] &&
         node.children[0].type == :lvar &&
         node.children[0].children[0].to_s == var_name
        acc << node.children[1] unless node.children[1] == :[]
      end
      node.children.each { |c| methods_called_on(c, var_name, acc) }
      acc
    end

    # If exactly one class in the project defines ALL the methods called
    # on the var, that class is the var's type.
    def sole_owner_of_methods_called_on(var_name, body)
      called = methods_called_on(body, var_name).uniq
      return nil if called.empty?
      candidates = nil
      called.each do |m|
        owners = @methods_owners[m.to_s]
        return nil if owners.empty?
        candidates = candidates ? candidates & owners : owners.dup
        return nil if candidates.empty?
      end
      return nil unless candidates.size == 1
      @class_full_names.fetch(candidates.first, candidates.first)
    end

    def retype_var_nodes(node, var_name)
      return unless node.is_a?(Parser::AST::Node)
      if %i[lvar arg].include?(node.type) && node.children[0].to_s == var_name
        @t[node] = scope_get(var_name)
      end
      node.children.each { |c| retype_var_nodes(c, var_name) }
    end

    def block_used_as_value?(node, name)
      return false unless node.is_a?(Parser::AST::Node)
      if node.type == :block_pass && node.children[0] &&
         node.children[0].type == :lvar &&
         node.children[0].children[0].to_s == name
        return true # forwarding f(&block) is a value use in Crystal terms
      end
      if node.type == :send && node.children[0] &&
         node.children[0].type == :lvar &&
         node.children[0].children[0].to_s == name
        return true
      end
      node.children.any? { |c| block_used_as_value?(c, name) }
    end

    def has_kw_args?(args_node)
      args_node.children.any? do |a|
        %i[kwarg kwoptarg kwrestarg].include?(a.type)
      end
    end

    def build_kwargs_info(def_node, mname, args_node)
      kwrest = args_node.children.find { |a| a.type == :kwrestarg }
      return nil unless kwrest
      info = { kwrest: kwrest.children[0].to_s, keys: [], defaults: {} }
      @kwargs_defs[def_node] = info
      # Collect fetch keys and default values from the body; call-site keys
      # are appended when the calls are walked.
      collect_fetches(def_body(def_node), info)
      info
    end

    # Body of a def/defs node (children differ: def is [name, args, body],
    # defs is [recv, name, args, body]).
    def def_body(node)
      node.type == :defs ? node.children[3] : node.children[2]
    end

    def collect_fetches(node, info)
      return unless node.is_a?(Parser::AST::Node)
      if node.type == :lvasgn && node.children[1] &&
         node.children[1].type == :send &&
         node.children[1].children[0] &&
         node.children[1].children[0].type == :lvar &&
         node.children[1].children[0].children[0].to_s == info[:kwrest] &&
         node.children[1].children[1] == :fetch
        key = node.children[1].children[2]
        if key && key.type == :sym
          k = key.children[0]
          info[:keys] << k unless info[:keys].include?(k)
          info[:defaults][k] ||= node.children[1].children[3]
          info[:defaults][:__drop] ||= {}.compare_by_identity
          info[:defaults][:__drop][node] = true
        end
      end
      node.children.each { |c| collect_fetches(c, info) }
    end

    # ---- **opts kwargs forwarding ----

    # Classify every **opts def that forwards kwargs (`T.m(**opts, ...)`):
    # its signature expands to the union of the targets' kwargs keys plus
    # the keys it reads, and each forwarding site becomes explicit named
    # arguments. P1 pure pass-through, P2 +reads, P3 +extras (emitted
    # literally at the site by the emitter), P4 multi-target (union;
    # conflicting defaults refuse). Shapes that cannot be resolved store
    # a refuse reason the emitter raises per file.
    def classify_kwargs_forwarding
      @kwargs_defs.each do |def_node, info|
        body = def_body(def_node)
        next unless body
        kwrest = info[:kwrest]
        sites = []
        # AST nodes compare structurally: two identical `**opts` splat
        # hashes would collide in a plain Hash, so every node-keyed map
        # here is compare_by_identity.
        reads = {}.compare_by_identity
        unrecognized = []
        consumed = []
        collect_kwrest_uses(body, kwrest, sites, reads, unrecognized, consumed)
        if sites.empty?
          # Pure dissolution (no forwarding): an unrecognized opts use
          # would emit a reference to the dissolved variable (or drop a
          # mismatched fetch-assign), so refuse instead. Recognized
          # direct reads (`opts[:k]`, inline fetches) become parameters
          # and the emitter rewrites each read node to its reference.
          unless unrecognized.empty?
            @kwargs_expand[def_node] = { params: [], forward: {}, reads: {},
                                         refuse: "unsupported use of **#{kwrest} (this def does not forward; only opts reads are convertible)" }
            next
          end
          next if reads.empty?
          reads.each do |node, pair|
            key, default = pair
            sym = key.to_sym
            unless info[:keys].include?(sym)
              info[:keys] << sym
              info[:defaults][sym] = default
            end
            @kwrest_reads[node] = key
          end
          next
        end
        params, refuse = kwargs_contract(def_node)
        forward = {}.compare_by_identity
        sites.each do |send_node, hash_node|
          target = resolve_forward_target(send_node)
          keys = []
          if target
            tparams, = kwargs_contract(target)
            keys = tparams.map { |k, _| k }
          end
          forward[hash_node] = keys
        end
        read_map = {}.compare_by_identity
        reads.each { |node, pair| read_map[node] = pair[0] }
        @kwargs_expand[def_node] = { params: params, forward: forward, reads: read_map, refuse: refuse }
        @kwrest_forward.merge!(forward)
        @kwrest_reads.merge!(read_map)
      end
    end

    # Every kwrest reference in a body must be a recognized pattern: a
    # read (`opts[:k]`, `opts.fetch(:k, d)`, `k = opts.fetch(:k, d)` with
    # a matching target name) or a forwarding site. Anything else makes
    # the def unconvertible (the emitted code would reference a variable
    # that no longer exists). reads: node => [key, default_node_or_nil];
    # consumed: nodes already handled as a receiver.
    def collect_kwrest_uses(node, kwrest, sites, reads, unrecognized, consumed)
      return unless node.is_a?(Parser::AST::Node)
      case node.type
      when :send
        recv, meth, *rest = node.children
        rest.each do |a|
          next unless a.type == :hash
          kwsplat = a.children.find { |c| c.type == :kwsplat }
          next unless kwsplat
          inner = kwsplat.children[0]
          if inner && inner.type == :lvar && inner.children[0].to_s == kwrest
            consumed << inner
            sites << [node, a]
          else
            unrecognized << node
          end
        end
        if recv && recv.type == :lvar && recv.children[0].to_s == kwrest
          key_node = rest[0]
          if (meth == :[] || meth == :fetch) && key_node && key_node.type == :sym
            consumed << recv
            # Keys are normalized to String (the explicit-kwargs path and
            # the signature emit with String keys). `opts[:k]` yields nil
            # for a missing key in Ruby, so the parameter defaults to a
            # synthesized nil node; `opts.fetch(:k)` without a default
            # raises, so it stays required (default node nil).
            default = meth == :fetch ? rest[1] : Parser::AST::Node.new(:nil)
            reads[node] = [key_node.children[0].to_s, default]
            return
          end
          unrecognized << node
          return
        end
      when :lvasgn
        target, value = node.children
        if value && value.type == :send && value.children[0] &&
           value.children[0].type == :lvar && value.children[0].children[0].to_s == kwrest &&
           value.children[1] == :fetch && value.children[2] && value.children[2].type == :sym
          # The lvasgn target is the bare name symbol (not an lvar node).
          if target.to_s == value.children[2].children[0].to_s
            consumed << value.children[0]
            reads[value] = [value.children[2].children[0].to_s, value.children[3]]
            Array(value.children[3]).each { |c| collect_kwrest_uses(c, kwrest, sites, reads, unrecognized, consumed) }
          else
            # `x = opts.fetch(:k, d)` with x != :k: the statement gets
            # dropped but x would stay undefined.
            unrecognized << node
          end
          return
        end
      when :lvar
        # Identity check: a structurally equal but distinct `(lvar opts)`
        # node was not the one consumed.
        if node.children[0].to_s == kwrest && consumed.none? { |c| c.equal?(node) }
          unrecognized << node
        end
        return
      end
      node.children.each do |c|
        collect_kwrest_uses(c, kwrest, sites, reads, unrecognized, consumed)
      end
    end

    # Full kwargs contract of a def: explicit kwargs keys plus, for
    # **opts, the keys it reads and the keys of every method it forwards
    # to (transitively through wrapper chains). Returns
    # [params, refuse_reason]; params = [[key, default_node_or_nil]].
    def kwargs_contract(def_node, seen = {})
      return [[], "recursive **opts forwarding (cycle through the chain)"] if seen[def_node]
      seen = seen.merge(def_node => true)
      # def is [name, args, body], defs is [recv, name, args, body].
      args_node = def_node.type == :defs ? def_node.children[2] : def_node.children[1]
      params = []
      args_node.children.each do |a|
        case a.type
        when :kwarg
          params << [a.children[0].to_s, nil]
        when :kwoptarg
          params << [a.children[0].to_s, a.children[1]]
        end
      end
      kwrest_node = args_node.children.find { |a| a.type == :kwrestarg }
      return [params, nil] unless kwrest_node
      body = def_body(def_node)
      return [params, nil] unless body
      kwrest = kwrest_node.children[0].to_s
      sites = []
      reads = {}.compare_by_identity
      unrecognized = []
      consumed = []
      collect_kwrest_uses(body, kwrest, sites, reads, unrecognized, consumed)
      unless unrecognized.empty?
        return [params, "unsupported use of **#{kwrest} (only reads and ** forwarding are convertible)"]
      end
      if sites.empty? && reads.empty?
        return [params, "the **#{kwrest} contract of #{def_name_label(def_node)} is not closed (no known keys)"]
      end
      reads.each do |_node, pair|
        key, default = pair
        unless merge_kw_param(params, [key, default])
          return [params, "conflicting defaults for keyword #{key} in **#{kwrest}"]
        end
      end
      sites.each do |send_node, _hash_node|
        target = resolve_forward_target(send_node)
        if target.nil?
          _, meth = send_node.children
          return [params, "cannot forward **#{kwrest}: the signature of #{meth} is unknown (no such method in this project)"]
        end
        tparams, treason = kwargs_contract(target, seen)
        return [params, treason] if treason
        if tparams.empty?
          _, meth = send_node.children
          return [params, "cannot forward **#{kwrest} to #{meth}: it accepts no keyword arguments"]
        end
        tparams.each do |entry|
          unless merge_kw_param(params, entry)
            return [params, "conflicting defaults for keyword #{entry[0]} in the **#{kwrest} forwarding chain"]
          end
        end
      end
      [params, nil]
    end

    # Merge [key, default] into params; nil when the key arrives with a
    # second, different default (the expanded wrapper cannot honor both).
    def merge_kw_param(params, entry)
      key, default = entry
      existing = params.find { |k, _| k == key }
      if existing
        if existing[1] && default && !node_eq?(existing[1], default)
          return nil
        end
        existing[1] ||= default
      else
        params << [key, default]
      end
      params
    end

    # The def a forwarding call resolves to (receiver instance type when
    # known; class-level calls bind to `def self.m`; else name-based).
    def resolve_forward_target(send_node)
      recv, meth, = send_node.children
      return nil unless meth
      name = meth.to_s
      if recv && %i[lvar ivar].include?(recv.type)
        inst = type(recv).find { |t| t.is_a?(InstanceT) }
        d = inst && def_for_instance(inst.path, meth)
        return d if d
      end
      if recv && recv.type == :const
        # Class-level call: bind to the receiver class's own `def self.m`.
        # Name-based resolution would confuse same-named defs across
        # namespaces (and can even pick the wrapper itself).
        cname = recv.children[1].to_s
        d = @self_defs_by_class[cname][name]
        return d if d
      end
      if recv && (recv.type == :const || recv.type == :self)
        selfdefs = (@defs_all[name] || []).select { |n| n.type == :defs }
        return selfdefs.first if selfdefs.size == 1
      end
      @defs[name]
    end

    def def_name_label(def_node)
      def_node.type == :defs ? "self.#{def_node.children[1]}" : def_node.children[0].to_s
    end

    # Structural equality of two AST nodes (default-value comparison).
    def node_eq?(a, b)
      return true if a.nil? && b.nil?
      return false if a.nil? || b.nil?
      return true if a.equal?(b)
      return false unless a.type == b.type
      return a.children == b.children if a.children.none? { |c| c.is_a?(Parser::AST::Node) }
      a.children.size == b.children.size &&
        a.children.zip(b.children).all? { |x, y|
          x.is_a?(Parser::AST::Node) && y.is_a?(Parser::AST::Node) ? node_eq?(x, y) : x == y
        }
    end

    def hash_new_node?(value)
      value && value.type == :send && value.children[1] == :new &&
        value.children[0] && value.children[0].type == :const &&
        value.children[0].children[0].nil? &&
        value.children[0].children[1] == :Hash &&
        value.children.size == 3
    end

    def hash_defproc_new?(call)
      call.type == :send && call.children[1] == :new &&
        call.children[0] && call.children[0].type == :const &&
        call.children[0].children[0].nil? &&
        call.children[0].children[1] == :Hash &&
        call.children.size == 2
    end

    def record_masgn_assign(target, vt, index)
      # ivasgn targets inside masgn never reach the :ivasgn case:
      # record them here.
      return unless target.type == :ivasgn
      iname = target.children[0].to_s
      @ivars[iname] = union(@ivars[iname] || [], vt)
      cname = @class_stack.last
      @ivars_by_class[cname][iname] = union(@ivars_by_class[cname][iname] || [], vt) if cname
      @masgn_ivar_order[cname][iname] = index if cname
    end

    # `if v ...` where `v = x.is_a?(K)`: record the mirrored predicate
    # on the condition's lvar node so the emitter can inline the
    # re-test and Crystal narrows the branches.
    def record_cond_pred(cond)
      c = cond
      c = c.children[0] if c && c.type == :send && c.children[1] == :! &&
                           c.children[0].is_a?(Parser::AST::Node)
      return unless c && c.type == :lvar
      pred = @is_a_preds[c.children[0].to_s]
      @cond_preds[c] = pred if pred
    end

    # `fail/raise ... unless @x.is_a?(K)`: execution continues only when
    # the guard holds, so @x carries K's types. Feeds the splat-param
    # annotations of `def initialize(*args)` masgns.
    def record_guard(cond, then_body, else_body)
      return unless cond && cond.type == :send && cond.children[1] == :is_a? &&
                    cond.children[0] && cond.children[0].type == :ivar &&
                    cond.children[2] && cond.children[2].type == :const &&
                    then_body.nil? && raising_send?(else_body)
      iname = cond.children[0].children[0].to_s
      types = guard_const_types(cond.children[2])
      @ivar_guards[iname] = union(@ivar_guards[iname] || [], types) if types.any?
    end

    def raising_send?(node)
      node.is_a?(Parser::AST::Node) && node.type == :send && node.children[0].nil? &&
        %i[fail raise].include?(node.children[1])
    end

    def guard_const_types(const_node)
      path = const_path(const_node)
      return [] unless path
      return @const_class_types[path] if @const_class_types.key?(path)
      case path
      when "Integer" then [:int, :int64]
      when "Float", "Numeric" then [:int, :int64, :float]
      when "String" then [:string]
      when "Symbol" then [:symbol]
      when "TrueClass", "FalseClass" then [:bool]
      when "NilClass" then [:nil]
      else
        [InstanceT.new(path)]
      end
    end

    # ---- tuple-return detection ----

    # Mark the defs whose returns are all same-arity array literals that
    # every call site destructures: their return arrays become tuple
    # literals so masgn targets get positional types. Called at the end
    # of each pass's walk_def (marks converge like @def_ret_cache).
    def mark_tuple_def(dnode, mname)
      # Aliased names have call sites we cannot see here.
      return if @alias_renames.values.include?(mname.to_sym)
      rets = def_return_exprs(dnode)
      return if rets.empty? || rets.include?(nil)
      return unless rets.all? do |r|
        r.type == :array && r.children.size >= 2 &&
          r.children.none? { |c| c.type == :splat }
      end
      arity = rets.first.children.size
      return unless rets.all? { |r| r.children.size == arity }
      sites = @send_sites[mname]
      return if sites.empty?
      return unless sites.all? { |s| @masgn_rhs[s] == arity }
      rets.each { |r| @tuple_arrays[r] = true }
      @tuple_defs[mname] = arity
      @tuple_pos[mname] = (0...arity).map do |i|
        union_all(rets.map { |r| type(r.children[i]) })
      end
    end

    # Value expressions of a def: explicit `return` values plus the
    # trailing expression(s) through control flow.
    def def_return_exprs(dnode)
      body = dnode.type == :def ? dnode.children[2] : dnode.children[3]
      exprs = []
      collect_return_values(body, exprs)
      tail_exprs(body).each { |t| exprs << t }
      exprs
    end

    def collect_return_values(node, out)
      return unless node.is_a?(Parser::AST::Node)
      out << node.children[0] if node.type == :return
      node.children.each { |c| collect_return_values(c, out) }
    end

    # Trailing value expression(s): begin -> last child, if -> both
    # branches, case -> branch bodies, rescue -> body + handlers. Loops
    # evaluate to nil; a missing branch is nil.
    def tail_exprs(node)
      return [nil] unless node.is_a?(Parser::AST::Node)
      case node.type
      when :return
        [node.children[0]]
      when :begin, :kwbegin
        node.children.empty? ? [nil] : tail_exprs(node.children.last)
      when :if
        tail_exprs(node.children[1]) + tail_exprs(node.children[2])
      when :case
        out = []
        node.children.drop(1).each do |w|
          next unless w
          if w.type == :when
            out.concat(tail_exprs(w.children.last)) if w.children.last
          else
            out.concat(tail_exprs(w))
          end
        end
        out
      when :rescue
        parts = node.children.dup
        ensure_node = parts.last && parts.last.type == :ensure ? parts.pop : nil
        out = tail_exprs(parts[0])
        parts.drop(1).each { |r| out.concat(tail_exprs(r)) }
        out.concat(tail_exprs(ensure_node.children[0])) if ensure_node
        out
      when :resbody
        tail_exprs(node.children[2])
      when :ensure
        tail_exprs(node.children[0])
      when :while, :until, :while_post, :until_post, :for
        [nil]
      else
        [node]
      end
    end

    # ---- kwargs call-site key recording ----

    # ---- scope helpers ----

    def push_scope
      @scopes.push({})
    end

    def pop_scope
      @scopes.pop
    end

    # Assignments merge into the outer scope when the variable already
    # exists there (blocks share variables with their enclosing scope);
    # block/def parameters always stay local.
    def scope_set(name, t, local_only: false)
      unless local_only
        @scopes.reverse_each do |s|
          if s.key?(name)
            s[name] = union(s[name], t)
            return
          end
        end
      end
      @scopes.last[name] = union(@scopes.last[name] || [], t)
    end

    def scope_get(name)
      @scopes.reverse_each do |s|
        return s[name] if s.key?(name)
      end
      [:unknown]
    end

    def union(a, b)
      (Array(a) | Array(b))
    end

    def union_all(lists)
      lists.reduce([]) { |acc, l| acc | Array(l) }
    end

    def const_name(node)
      return "?" unless node
      if node.type == :const
        node.children[1].to_s
      elsif node.type == :cbase
        ""
      else
        const_name(node.children[0])
      end
    end

    def const_path(node)
      return "" unless node
      case node.type
      when :const
        base = node.children[0]
        base ? "#{const_path(base)}::#{node.children[1]}" : node.children[1].to_s
      when :cbase
        ""
      else
        const_path(node.children[0])
      end
    end
  end
end
