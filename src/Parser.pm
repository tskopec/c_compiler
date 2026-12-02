package Parser;
use strict;
use warnings;
use feature qw(say state signatures);

use ADT::ParseASDL;
use ADT::AlgebraicTypes qw(:LEX :AST :T :C :STOR);
use TypeUtils qw(/^MAX_/);

BEGIN {
	# Local data types
	my @asdl_lines = split /\n/, q{
		Declarator =
			Identifier(string name)
			| PointerDeclarator(Declarator declarator)
			| ArrayDeclarator(Declarator declarator, int size)
			| FunDeclarator(ParamInfo* params, Declarator declarator)
		ParamInfo = Param(T_Type type, Declarator declarator)
		AbstractDeclarator =
			AbstractPointer(AbstractDeclarator declarator)
			| AbstractArray(AbstractDeclarator declarator, int size)
			| AbstractBase
	};
	ADT::AlgebraicTypes::introduce_types('Parser', @asdl_lines);
}

use constant MAX_PRECEDENCE => 100;

my @TOKENS;

sub parse {
	@TOKENS = @_;
	return parse_program();
}

sub parse_program {
	my @declarations;
	while (@TOKENS) {
		push(@declarations, parse_declaration() // die "cant parse declaration");
	}
	return AST_Program(\@declarations);
}

sub parse_declaration {
	my ($type, $storage_class) = parse_specifiers();
	return undef unless defined $type;
	if ($type->is('T_Struct') && (next_is('LEX_Symbol', '{') || next_is('LEX_Symbol', ';'))) {
		my @members;
		if (expect_maybe('LEX_Symbol', '{')) {
			until (expect_maybe('LEX_Symbol', '}')) {
				my ($member_type, $member_storage_class) = parse_specifiers();
				die "member cant have storage class" if defined($member_storage_class);
				my $member_declarator = parse_declarator();
				my ($member_name, $member_declarator_type) = process_declarator($member_declarator, $member_type);
				die "fun members not supported" if ($member_declarator_type->is('T_FunType'));
				push @members, AST_Member($member_name, $member_declarator_type);
				expect('LEX_Symbol', ';');
			}
			die "empty struct" unless @members;
		}
		expect('LEX_Symbol', ';');
		return AST_StructDeclaration($type->get('tag'), \@members);
	} else {
		my $declarator = parse_declarator();
		my ($name, $declarator_type, $params) = process_declarator($declarator, $type);
		if ($declarator_type->is('T_FunType')) {
			my $body = expect_maybe('LEX_Symbol', '{')
				? parse_block()
				: (expect('LEX_Symbol', ';') ? undef : die "missing body or semicolon");
			return AST_FunDeclaration($name, $params, $body, $declarator_type, $storage_class);
		} else {
			my $init = expect_maybe('LEX_Operator', '=') ? parse_initializer() : undef;
			expect('LEX_Symbol', ';');
			return AST_VarDeclaration($name, $init, $declarator_type, $storage_class);
		}
	}
}

sub parse_initializer {
	if (expect_maybe('LEX_Symbol', '{')) {
		my @inits;
		while (1) {
			last if (expect_maybe('LEX_Symbol', '}'));
			push(@inits, parse_initializer());
			unless (expect_maybe('LEX_Symbol', ',')) {
				expect('LEX_Symbol', '}');
				last;
			}
		}
		die "empty initializer" unless @inits;
		return AST_CompoundInit(\@inits, T_DummyType);
	} else {
		return AST_SingleInit(parse_expr(0), T_DummyType);
	}
}

sub parse_specifiers {
	my (@storage_specs, @type_specs, $struct_tag);
	my $kw;
	while (1) {
		if ($kw = expect_maybe('LEX_Keyword', 'int', 'long', 'double', 'signed', 'unsigned', 'char', 'void')) {
			push @type_specs, $kw->get('word');
		} elsif ($kw = expect_maybe('LEX_Keyword', 'struct')) {
			$struct_tag = expect('LEX_Identifier')->get('name');
			push @type_specs, $kw->get('word');
		} elsif ($kw = expect_maybe('LEX_Keyword', 'static', 'extern')) {
			push @storage_specs, $kw->get('word');
		} else { last }
	}
	die "too many storage specs: @{[ @storage_specs ]}" if (@storage_specs > 1);
	if (@type_specs == 0) {
		return (@storage_specs == 0) ? () : die "missing type specifier";
	}
	return (parse_type(\@type_specs, $struct_tag), parse_storage_class(@storage_specs));
}

sub parse_type {
	my ($specifiers, $struct_tag) = @_;
	my %freqs;
	$freqs{$_}++ for ($specifiers->@*);
	die "duplicate type spec: " . join(",", @_) if (grep { $_ > 1 } (values %freqs));
	die "type both signed & unsigned" if ($freqs{signed} && $freqs{unsigned});
	for (qw(double void struct)) {
		die "$_ cant be combined with others" if ($freqs{$_} && keys(%freqs) > 1);
	}
	if ($freqs{char}) {
		while (my ($word, $count) = each %freqs) {
			die "char can be combined only with signed/unsigned" if ($count && $word !~ /^char|signed|unsigned$/);
		}
		return $freqs{signed} ? T_SChar
			   : $freqs{unsigned} ? T_UChar
			   : T_Char;
	}
	return T_Struct($struct_tag) if ($freqs{struct});
	return T_Void if ($freqs{void});
	return T_Double if ($freqs{double});
	return T_ULong if ($freqs{long} && $freqs{unsigned});
	return T_UInt if ($freqs{unsigned});
	return T_Long if ($freqs{long});
	return T_Int;
}

sub parse_storage_class {
	my $storage_spec = shift;
	if (!defined $storage_spec) { return undef }
	if ($storage_spec eq 'static') { return STOR_Static }
	if ($storage_spec eq 'extern') { return STOR_Extern }
	die "unknown storage specifier: $storage_spec";
}

sub parse_declarator {
	my $declarator;
	if (my $id = expect_maybe('LEX_Identifier')) {
		$declarator = Identifier($id->get('name'));
	} elsif (expect_maybe('LEX_Operator', '*')) {
		$declarator = PointerDeclarator(parse_declarator());
	} elsif (expect_maybe('LEX_Symbol', '(')) {
		my $inner_decl = parse_declarator();
		expect('LEX_Symbol', ')');
		$declarator = $inner_decl;
	} else {
		die "cant parse declarator: " . peek();
	}

	if (expect_maybe('LEX_Symbol', '(')) {
		$declarator = FunDeclarator(parse_params_list(), $declarator);
	} elsif (expect_maybe('LEX_Symbol', '[')) {
		do {
			my $size = parse_array_size();
			expect('LEX_Symbol', ']');
			$declarator = ArrayDeclarator($declarator, $size);
		} while (expect_maybe('LEX_Symbol', '['));
	}
	return $declarator;
}

sub parse_params_list {
	if (my $void_kw = expect_maybe('LEX_Keyword', 'void')) {
		return [] if (expect_maybe('LEX_Symbol', ')'));
		unshift(@TOKENS, $void_kw);
	}
	my @list;
	while (1) {
		my ($type, $storage) = parse_specifiers();
		die "invalid specifiers for fun param: $type $storage" if (!defined $type || defined $storage);
		push(@list, Param($type, parse_declarator()));
		last if expect_maybe('LEX_Symbol', ')');
		expect('LEX_Symbol', ',');
	}
	return \@list;
}

sub parse_array_size {
	my $token = shift @TOKENS;
	return $token->match({
		"LEX_IntConstant, LEX_UIntConstant, LEX_LongConstant, LEX_ULongConstant" => sub($val) {
			die "bad array size: $val" unless ($val > 0);
			return $val;
		},
		LEX_CharConstant => sub($val) {
			return ord($val);
		},
		default => sub {
			die "only supports constant array sizes (but got $token)";
		}
	});
}

sub process_declarator {
	my ($decl, $base_type) = @_;
	$decl->match({
		Identifier => sub($name) {
			return ($name, $base_type, []);
		},
		PointerDeclarator => sub($inner_decl) {
			return process_declarator($inner_decl, T_Pointer($base_type));
		},
		FunDeclarator => sub($params, $inner_decl) {
			if ($inner_decl->is('Identifier')) {
				my (@params, @param_types);
				for my $p (@$params) {
					my ($param_name, $param_type) = process_declarator($p->get('declarator'), $p->get('type'));
					die "fun pointers not supported" if $param_type->is('T_FunType');
					push @params, $param_name;
					push @param_types, $param_type;
				}
				return ($inner_decl->get('name'), T_FunType(\@param_types, $base_type), \@params);
			} else {
				die "inner declarator must be simple identifier: $inner_decl";
			}
		},
		ArrayDeclarator => sub($inner_decl, $size) {
			return process_declarator($inner_decl, T_Array($base_type, $size));
		},
		default => sub { die "bad declarator $decl, type $base_type"; }
	});
}

sub parse_block {
	my @items;
	while (@TOKENS) {
		return AST_Block(\@items) if (expect_maybe('LEX_Symbol', '}'));
		push @items, parse_block_item();
	}
	die "missing closing brace";
}

sub parse_block_item {
	my $decl = parse_declaration();
	return AST_BlockDeclaration($decl) if (defined $decl);
	my $stat = parse_statement();
	return AST_BlockStatement($stat) if (defined $stat);
	die "cant parse block item";
}

sub parse_statement {
	if (expect_maybe('LEX_Keyword', 'return')) {
		my $ret_val = next_is('LEX_Symbol', ';') ? undef : parse_expr(0);
		expect('LEX_Symbol', ';');
		return AST_Return($ret_val);
	} elsif (expect_maybe('LEX_Symbol', '{')) {
		return AST_Compound(parse_block());
	} elsif (expect_maybe('LEX_Symbol', ';')) {
		return AST_Null();
	} elsif (expect_maybe('LEX_Keyword', 'if')) {
		expect('LEX_Symbol', '(');
		my $cond = parse_expr(0);
		expect('LEX_Symbol', ')');
		my $then = parse_statement();
		my $else = parse_statement() if expect_maybe('LEX_Keyword', 'else');
		return AST_If($cond, $then, $else);
	} elsif (expect_maybe('LEX_Keyword', 'break')) {
		expect('LEX_Symbol', ';');
		return AST_Break('dummy');
	} elsif (expect_maybe('LEX_Keyword', 'continue')) {
		expect('LEX_Symbol', ';');
		return AST_Continue('dummy');
	} elsif (expect_maybe('LEX_Keyword', 'while')) {
		expect('LEX_Symbol', '(');
		my $cond = parse_expr(0);
		expect('LEX_Symbol', ')');
		my $body = parse_statement();
		return AST_While($cond, $body, 'dummy');
	} elsif (expect_maybe('LEX_Keyword', 'do')) {
		my $body = parse_statement();
		expect('LEX_Keyword', 'while') && expect('LEX_Symbol', '(');
		my $cond = parse_expr(0);
		expect('LEX_Symbol', ')') && expect('LEX_Symbol', ';');
		return AST_DoWhile($body, $cond, 'dummy');
	} elsif (expect_maybe('LEX_Keyword', 'for')) {
		expect('LEX_Symbol', '(');
		my $init = parse_for_init();
		my $cond = parse_opt_expr(';');
		my $post = parse_opt_expr(')');
		my $body = parse_statement();
		return AST_For($init, $cond, $post, $body, 'dummy');
	} else {
		my $expr = parse_expr(0);
		expect('LEX_Symbol', ';');
		return AST_ExprStatement($expr);
	}
}

sub parse_for_init {
	my $decl = parse_declaration();
	if (defined $decl) {
		die "fun declaration in for init" if ($decl->is('AST_FunDeclaration'));
		return AST_ForInitDeclaration($decl);
	}
	my $opt_e = parse_opt_expr(';');
	return AST_ForInitExpression($opt_e);
}

sub parse_opt_expr {
	my $end_symbol = shift;
	unless (expect_maybe('LEX_Symbol', $end_symbol)) {
		my $expr = parse_expr(0);
		expect('LEX_Symbol', $end_symbol);
		return $expr;
	}
	return undef;
}

sub parse_expr {
	my $min_prec = shift;
	my $left = parse_factor();
	while (peek()->is('LEX_Operator')) {
		my $op = peek()->get('op');
		last if $op eq ':';
		last if ((my $current_precedence = get_precedence($op)) < $min_prec);
		if ($op eq '=') {
			shift @TOKENS;
			my $right = parse_expr($current_precedence);
			$left = AST_Assignment($left, $right, T_DummyType());
		} elsif ($op eq '?') {
			shift @TOKENS;
			my $then = parse_expr(0);
			expect('LEX_Operator', ':');
			my $else = parse_expr($current_precedence);
			$left = AST_Conditional($left, $then, $else, T_DummyType());
		} else {
			my $op_token = shift @TOKENS;
			my $op_node = parse_binop($op_token);
			my $right = parse_expr($current_precedence + 1);
			$left = AST_Binary($op_node, $left, $right, T_DummyType());
		}
	}
	return $left;
}

sub parse_factor {
	my $token = shift @TOKENS;
	my $result = $token->match({
		"LEX_IntConstant, LEX_LongConstant" => sub($val) {
			die "too large: $val" if ($val > MAX_LONG);
			return AST_ConstantExpr(C_ConstLong($val), T_Long) if ($token->is('LEX_LongConstant') || $val > MAX_INT);
			return AST_ConstantExpr(C_ConstInt($val), T_Int);
		},
		"LEX_UIntConstant, LEX_ULongConstant" => sub($val) {
			die "too large $val" if ($val > MAX_ULONG);
			return AST_ConstantExpr(C_ConstULong($val), T_ULong) if ($token->is('LEX_ULongConstant') || $val > MAX_UINT);
			return AST_ConstantExpr(C_ConstUInt($val), T_UInt);
		},
		LEX_FPConstant => sub($val) {
			return AST_ConstantExpr(C_ConstDouble($val), T_Double);
		},
		LEX_CharConstant => sub($val) {
			return AST_ConstantExpr(C_ConstInt(ord($val)), T_Int);
		},
		LEX_StringLiteral => sub($val) {
			while (peek()->is('LEX_StringLiteral')) {
				$val .= shift(@TOKENS)->get('val');
			}
			return AST_String($val, T_Array(T_Char, length($val) + 1));
		},
		LEX_Identifier => sub($name) {
			if (expect_maybe('LEX_Symbol', '(')) {
				if (expect_maybe('LEX_Symbol', ')')) {
					return AST_FunctionCall($name, [], T_DummyType);
				} else {
					my @args;
					while (1) {
						push(@args, parse_expr(0));
						last if (expect_maybe('LEX_Symbol', ')'));
						expect('LEX_Symbol', ',');
					}
					return AST_FunctionCall($name, \@args, T_DummyType);
				}
			} else {
				return AST_Var($name, T_DummyType);
			}
		},
		LEX_Operator => sub($op) {
			if ($op eq '*') {
				return AST_Dereference(parse_factor(), T_DummyType);
			} elsif ($op eq '&') {
				return AST_AddrOf(parse_factor(), T_DummyType);
			} else {
				return AST_Unary(parse_unop($op), parse_factor(), T_DummyType);
			}
		},
		LEX_Symbol => sub($char) {
			if ($char eq '(') {
				my ($type, $storage) = parse_specifiers();
				die "storage specifier in cast" if (defined $storage);
				if (defined $type) {
					my $declarator = parse_abstract_declarator();
					$type = process_abstract_declarator($declarator, $type);
					expect("LEX_Symbol", ")");
					my $expr = parse_expr(MAX_PRECEDENCE);
					return AST_Cast($expr, $type);
				} else {
					my $inner = parse_expr(0);
					expect("LEX_Symbol", ")");
					return $inner;
				}
			} else {
				die "cant parse factor: symbol '$char'";
			}
		},
		LEX_Keyword => sub($word) {
			if ($word eq 'sizeof') {
				if (expect_maybe('LEX_Symbol', '(')) {
					my ($type, $storage) = parse_specifiers();
					die "storage specifier in cast" if (defined $storage);
					my $result = defined($type)
						? AST_SizeOfT(process_abstract_declarator(parse_abstract_declarator(), $type), $type)
						: AST_SizeOf(parse_expr(0), T_DummyType);
					expect("LEX_Symbol", ")");
					return $result;
				}
				return AST_SizeOf(parse_expr(MAX_PRECEDENCE), T_DummyType);
			}
			die "cant parse $token as factor";
		},
		default => sub {
			die "cant parse $token as factor";
		}
	});
	while (my $next = expect_maybe('LEX_Symbol', '[') || expect_maybe('LEX_Operator', '->', '.')) {
		$next->match({
			LEX_Symbol => sub($bracket) {
				$result = AST_Subscript($result, parse_expr(0), T_DummyType);
				expect('LEX_Symbol', ']');
			},
			LEX_Operator => sub($op) {
				$result = ($op eq '->') ? AST_Arrow($result, expect('LEX_Identifier')->get('name'), T_DummyType)
						: ($op eq '.') ? AST_Dot($result, expect('LEX_Identifier')->get('name'), T_DummyType)
						: die "wtf $op";
			},
			default => sub { die "wtf $next" }
		});
	}
	return $result;
}

sub parse_abstract_declarator {
	my $declarator;
	if (expect_maybe('LEX_Operator', '*')) {
		$declarator = AbstractPointer(parse_abstract_declarator());
	} elsif (expect_maybe('LEX_Symbol', '(')) {
		my $inner_decl = parse_abstract_declarator();
		expect('LEX_Symbol', ')');
		$declarator = $inner_decl;
	} elsif (expect_maybe('LEX_Symbol', ')')) {
		$declarator = AbstractBase;
		unshift(@TOKENS, LEX_Symbol(')')); # TODO nejde to lip? peek?
	}

	if (expect_maybe('LEX_Symbol', '[')) {
		$declarator //= AbstractBase;
		do {
			my $size = parse_array_size();
			expect('LEX_Symbol', ']');
			$declarator = AbstractArray($declarator, $size);
		} while (expect_maybe('LEX_Symbol', '['));
	}
	die("cant parse declarator " . peek()) unless defined $declarator;
	return $declarator;
}

sub process_abstract_declarator {
	my ($decl, $base_type) = @_;
	$decl->match({
		AbstractBase => $base_type,
		AbstractPointer => sub($inner_decl) {
			return process_abstract_declarator($inner_decl, T_Pointer($base_type));
		},
		AbstractArray => sub($inner_decl, $size) {
			return process_abstract_declarator($inner_decl, T_Array($base_type, $size));
		},
		default => sub { die "bad abstract declarator $decl, type $base_type" }
	});
}

sub parse_identifier {
	my $token = shift @TOKENS;
	return $token->is('LEX_Identifier') ? $token->get('name') : die "$token not identifier";
}

sub parse_unop {
	my $op = shift;
	state $map = {
		'-' => AST_Negate(),
		'~' => AST_Complement(),
		'!' => AST_Not(),
	};
	return $map->{$op} // die "unknown unop $op";
}

sub parse_binop {
	my $op = shift()->get('op');
	state $map = {
		'+' => AST_Add,
		'-' => AST_Subtract,
		'*' => AST_Multiply,
		'/' => AST_Divide,
		'%' => AST_Remainder,
		'&&' => AST_And,
		'||' => AST_Or,
		'==' => AST_Equal,
		'!=' => AST_NotEqual,
		'<' => AST_LessThan,
		'<=' => AST_LessOrEqual,
		'>' => AST_GreaterThan,
		'>=' => AST_GreaterOrEqual,
	};
	return $map->{$op} // die "unknown binop: $op";
}

sub get_precedence {
	my $op = shift;
	return 50 if $op =~ m{[*/%]};
	return 45 if $op =~ /[+-]/;
	return 35 if $op =~ /<=|>=|<|>/;
	return 30 if $op =~ /==|!=/;
	return 10 if $op eq '&&';
	return 5 if $op eq '||';
	return 3 if $op eq '?';
	return 1 if $op eq '=';
	die "no precedence defined for $op";
}

sub peek {
	return $TOKENS[shift() // 0] // die 'peek: no more tokens';
}

sub next_is {
	my ($tag, $val) = @_;
	return _expect(tag => $tag, possible_vals => [ $val // () ], fatal => 0, consume => 0);
}

sub expect {
	my ($tag, $val) = @_;
	return _expect(tag => $tag, possible_vals => [ $val // () ], fatal => 1, consume => 1);
}

sub expect_maybe {
	my ($tag, @possible_vals) = @_;
	return _expect(tag => $tag, possible_vals => \@possible_vals, fatal => 0, consume => 1);
}

sub _expect {
	my %args = @_;
	my $next = peek();
	if ($next->is($args{tag})) {
		my $val = $next->value_by_index(0);
		if (!$args{possible_vals}->@* || grep { $val eq $_ } $args{possible_vals}->@*) {
			return $args{consume} ? shift @TOKENS : 1;
		}
	}
	if ($args{fatal}) {
		die(sprintf("syntax err -> expected: %s (%s), but found: %s",
			$args{tag}, join(',', $args{possible_vals}->@*), $next));
	}
	return 0;
}

1;
