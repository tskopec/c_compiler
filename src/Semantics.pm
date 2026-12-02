package Semantics;
use strict;
use warnings;
use feature qw(say state isa signatures);

use ADT::AlgebraicTypes qw(:AST :C :ATT :INI :STOR :T is_ADT);
use TypeUtils qw(/^MAX_/ get_common_type get_common_pointer_type convert_type convert_as_if_by_assignment types_equal
	create_const get_static_init flatten_init is_arithmetic is_integer is_character is_scalar is_complete is_incomplete_struct
	is_pointer_to_complete is_array_of_incomplete validate_type_specifier alignment_of size_of);
use Utils qw(align_to);

our (%symbol_table, # name => { type, attrs }
					# _______________________
	%type_table); 	# name => { alignment, size,
					# members => { 	membr1 => { member_name, member_type, offset },
					#   			membr2 => {...},
					#   			'*' => [vseci membri] } }

sub run {
	(%symbol_table, %type_table) = ();
	my $ast = shift;
	resolve_ids($ast);
	check_type($ast);
	label_loops($ast);
}

#1# IDENTIFIER RESOLUTION ##########################################
sub resolve_ids {
	my $program = shift;
	my ($ids_map, $tag_map) = ({}, {});
	for my $decl (@{$program->get('declarations')}) {
		$decl->match({
			AST_FunDeclaration => sub($name, $params, $body, $type, $storage) {
				resolve_fun_declaration_ids($name, $params, $body, $type, $storage, $ids_map, $tag_map, 0);
			},
			AST_VarDeclaration => sub($name, $init, $type, $storage) {
				resolve_top_level_var_declaration_ids($name, $init, $type, $storage, $ids_map, $tag_map);
			},
			AST_StructDeclaration => sub($tag, $members) {
				resolve_struct_declaration($decl, $tag_map);
			},
			default => sub {
				die "unknown declaration: $decl";
			}
		});
	}
}

sub resolve_fun_declaration_ids {
	my ($name, $params, $body, $fun_type, $storage,
		$ids_map, $tag_map, $in_block_scope) = @_;
	if ($in_block_scope) {
		die "nested fun definition" if (defined $body);
		die "static nested fun" if (is_ADT($storage, 'STOR_Static'));
	}
	resolve_type($fun_type, $tag_map);
	if (exists $ids_map->{$name}) {
		my $previous_entry = $ids_map->{$name};
		if ($previous_entry->{from_this_scope} && !$previous_entry->{has_linkage}) {
			die "duplicate function declaration $name";
		}
	}
	$ids_map->{$name} = { uniq_name => $name, from_this_scope => 1, has_linkage => 1 };
	my ($new_ids, $new_tags) = make_inner_scope_map($ids_map, $tag_map);
	for (my $i = 0; $i < @$params; $i++) {
		my $temp_var_dec = AST_VarDeclaration($params->[$i], undef, $fun_type->get('param_types')->[$i], undef);
		resolve_local_var_declaration_ids($temp_var_dec, $new_ids, $new_tags);
		$params->[$i] = $temp_var_dec->get('name');
	}
	if (defined $body) {
		my $items = $body->get('items');
		resolve_block_item_ids($_, $new_ids, $new_tags) for @$items;
	}
}

sub resolve_top_level_var_declaration_ids {
	my ($name, $init, $type, $storage,
		$ids_map, $tag_map) = @_;
	resolve_type($type, $tag_map);
	$ids_map->{$name} = { uniq_name => $name, from_this_scope => 1, has_linkage => 1 };
}

sub resolve_local_var_declaration_ids {
	my ($declaration, $ids_map, $tag_map) = @_;
	my ($name, $init, $type, $storage) = $declaration->values_in_order('AST_VarDeclaration');
	resolve_type($type, $tag_map);
	if (exists $ids_map->{$name}
		&& $ids_map->{$name}{from_this_scope}
		&& !($ids_map->{$name}{has_linkage} && is_ADT($storage, 'STOR_Extern'))) {
		die "multiple declarations of $name in this scope, some without linkage";
	}
	if (is_ADT($storage, 'STOR_Extern')) {
		$ids_map->{$name} = { uniq_name => $name, from_this_scope => 1, has_linkage => 1 };
	} else {
		$declaration->set('name', unique_name($name));
		$ids_map->{$name} = { uniq_name => $declaration->get('name'), from_this_scope => 1, has_linkage => 0 };
		resolve_initializer_ids($init, $ids_map, $tag_map) if (defined $init);
	}
}

sub resolve_struct_declaration {
	my ($declaration, $tag_map) = @_;
	my ($user_tag, $uniq_tag) = ($declaration->get('tag'), undef);
	if (exists($tag_map->{$user_tag}) && $tag_map->{$user_tag}{from_this_scope}) {
		$uniq_tag = $tag_map->{$user_tag}{uniq_tag};
	} else {
		$uniq_tag = unique_name($user_tag);
		$tag_map->{$declaration->get('tag')} = { uniq_tag => $uniq_tag, from_this_scope => 1 };
	}
	for my $m ($declaration->get('members')->@*) {
		resolve_type($m->get('type'), $tag_map);
	}
	$declaration->set('tag', $uniq_tag);
}

sub resolve_initializer_ids {
	my ($init, $ids_map, $tag_map) = @_;
	$init->match({
		AST_SingleInit => sub($expr, $type) {
			resolve_expr_ids($expr, $ids_map, $tag_map);
			resolve_type($type, $tag_map);
		},
		AST_CompoundInit => sub($inits, $type) {
			resolve_initializer_ids($_, $ids_map, $tag_map) for @$inits;
			resolve_type($type, $tag_map);
		},
		default => sub { die "bad initializer type: $init" }
	});
}

sub resolve_block_item_ids {
	my ($item, $ids_map, $tag_map) = @_;
	$item->match({
		AST_BlockDeclaration => sub($decl) {
			$decl->match({
				AST_VarDeclaration => sub($name, $init, $type, $storage) {
					resolve_local_var_declaration_ids($decl, $ids_map, $tag_map);
				},
				AST_FunDeclaration => sub($name, $params, $body, $type, $storage) {
					die "local fun definition: $name" if (defined $body);
					resolve_fun_declaration_ids($name, $params, $body, $type, $storage, $ids_map, $tag_map, 1);
				},
				AST_StructDeclaration => sub($tag, $members) {
					resolve_struct_declaration($decl, $tag_map);
				}
			});
		},
		AST_BlockStatement => sub($stat) {
			resolve_statement_ids($stat, $ids_map, $tag_map);
		},
	});
}

sub resolve_statement_ids {
	my ($statement, $ids_map, $tag_map) = @_;
	$statement->match({
		"AST_Return, AST_ExprStatement" => sub($e) {
			resolve_expr_ids($e, $ids_map, $tag_map) if (defined $e);
		},
		AST_Null => sub() { ; },
		AST_If => sub($cond, $then, $else) {
			resolve_expr_ids($cond, $ids_map, $tag_map);
			resolve_statement_ids($then, $ids_map, $tag_map);
			resolve_statement_ids($else, $ids_map, $tag_map) if (defined $else);
		},
		AST_Compound => sub($block) {
			my $items = $block->get('items');
			my ($new_ids, $new_tags) = make_inner_scope_map($ids_map, $tag_map);
			resolve_block_item_ids($_, $new_ids, $new_tags) for @$items;
		},
		AST_While => sub($cond, $body, $label) {
			resolve_expr_ids($cond, $ids_map, $tag_map);
			resolve_statement_ids($body, $ids_map, $tag_map);
		},
		AST_DoWhile => sub($body, $cond, $label) {
			resolve_statement_ids($body, $ids_map, $tag_map);
			resolve_expr_ids($cond, $ids_map, $tag_map);
		},
		AST_For => sub($init, $cond, $post, $body, $label) {
			my ($new_ids, $new_tags) = make_inner_scope_map($ids_map, $tag_map);
			$init->match({
				AST_ForInitDeclaration => sub($decl) {
					resolve_local_var_declaration_ids($decl, $new_ids, $new_tags);
				},
				AST_ForInitExpression => sub($expr) {
					resolve_opt_expr_ids($expr, $new_ids, $new_tags);
				}
			});
			resolve_opt_expr_ids($cond, $new_ids, $new_tags);
			resolve_opt_expr_ids($post, $new_ids, $new_tags);
			resolve_statement_ids($body, $new_ids, $new_tags);
		},
		"AST_Break, AST_Continue" => sub($label) { ; },
		default => sub {
			die "unknown statement $statement"
		}
	});
}

sub resolve_opt_expr_ids {
	my ($expr, $ids_map, $tag_map) = @_;
	resolve_expr_ids($expr, $ids_map, $tag_map) if (defined $expr);
}

sub resolve_expr_ids {
	my ($expr, $ids_map, $tag_map) = @_;
	$expr->match({
		AST_ConstantExpr => sub($const, $type) { ; },
		AST_Cast => sub($e, $type) {
			resolve_expr_ids($e, $ids_map, $tag_map);
		},
		AST_Var => sub($name, $type) {
			$expr->set('ident', ($ids_map->{$name}{uniq_name} // die "undeclared variable $name"));
		},
		AST_Unary => sub($op, $e, $type) {
			resolve_expr_ids($e, $ids_map, $tag_map);
		},
		AST_Binary => sub($op, $e1, $e2, $type) {
			resolve_expr_ids($_, $ids_map, $tag_map) for ($e1, $e2);
		},
		AST_Assignment => sub($le, $re, $type) {
			resolve_expr_ids($_, $ids_map, $tag_map) for ($le, $re);
		},
		AST_Conditional => sub($cond, $then, $else, $type) {
			resolve_expr_ids($_, $ids_map, $tag_map) for ($cond, $then, $else);
		},
		AST_FunctionCall => sub($name, $args, $type) {
			$expr->set('ident', ($ids_map->{$name}{uniq_name} // die "calling undeclared function $name"));
			resolve_expr_ids($_, $ids_map, $tag_map) for @$args;
		},
		AST_Dereference => sub($e, $type) {
			resolve_expr_ids($e, $ids_map, $tag_map);
		},
		AST_AddrOf => sub($e, $type) {
			resolve_expr_ids($e, $ids_map, $tag_map);
		},
		AST_Subscript => sub($e1, $e2, $type) {
			resolve_expr_ids($_, $ids_map, $tag_map) for ($e1, $e2);
		},
		AST_String => sub($val, $type) { ; },
		AST_SizeOf => sub($e, $type) {
			resolve_expr_ids($e, $ids_map, $tag_map);
		},
		AST_SizeOfT => sub($of_type, $type) { ; },
		AST_Dot => sub($struct, $member, $type) {
			resolve_expr_ids($struct, $ids_map, $tag_map);
		},
		AST_Arrow => sub($struct, $pointer, $type) {
			resolve_expr_ids($struct, $ids_map, $tag_map);
		},
		default => sub {
			die "unknown expression $expr"
		}
	});
	resolve_type($expr->get('type'), $tag_map);
}

sub resolve_type {
	my ($type, $tag_map) = @_;
	$type->match({
		T_Struct => sub($tag) {
			if ($tag !~ /\.\d+$/) {
				# prasarna, TODO spravit to aby se kazdy typ resolvoval jenom jednou
				die "undeclared struct $tag" unless (exists $tag_map->{$tag});
				$type->set('tag', $tag_map->{$tag}{uniq_tag});
			}
		},
		T_Pointer => sub($to_type) {
			resolve_type($to_type, $tag_map);
		},
		T_Array => sub($elem_type, $size) {
			resolve_type($elem_type, $tag_map);
		},
		T_FunType => sub($param_types, $return_type) {
			resolve_type($_, $tag_map) for (@$param_types, $return_type);
		},
		default => sub { ; }
	});
}

sub unique_name {
	return shift() . '.' . $::global_counter++;
}

sub make_inner_scope_map {
	return map {
		my $src_map = $_;
		my $result = {};
		while (my ($name_in_src, $properties) = each %$src_map) {
			while (my ($k, $v) = each %$properties) {
				$result->{$name_in_src}{$k} = $v;
			}
			$result->{$name_in_src}{from_this_scope} = 0;
		};
		$result;
	} @_;

}


#2# TYPE CHECKING ##########################################
sub check_type {
	state $current_fun_ret_type;
	my ($node, $parent_node) = @_;
	if ($node isa 'ADT::ADT') {
		$node->match({
			AST_Program => sub($declarations) {
				for my $declaration (@$declarations) {
					if (is_ADT($declaration, 'AST_FunDeclaration')) {
						$current_fun_ret_type = $declaration->get('type')->get('ret_type');
					}
					check_type($declaration, $node);
				}
			},
			AST_FunDeclaration => sub($name, $params, $body, $fun_type, $storage) {
				die "cant return array: $name" if ($current_fun_ret_type->is('T_Array'));
				my $has_body = defined($body);
				my $already_defined = 0;
				my $global = not is_ADT($storage, 'STOR_Static');
				validate_type_specifier($fun_type);
				my @decayed_param_types = map { $_->is('T_Array') ? T_Pointer($_->get('elem_type')) : $_ } $fun_type->get('param_types')->@*;
				$fun_type->set('param_types', \@decayed_param_types);

				if (exists $symbol_table{$name}) {
					$already_defined = get_symbol_attr($name, 'defined');
					die "incompatible declarations: $name" if (!types_equal(get_symbol_attr($name, 'type'), $fun_type));
					die "fun defined multiple times: $name" if ($already_defined && $has_body);
					die "static fun declaration after non-static" if (get_symbol_attr($name, 'global') && !$global);
					$global = get_symbol_attr($name, 'global');
				}
				$symbol_table{$name} = {
					type => $fun_type,
					attrs => ATT_FunAttrs(
						($already_defined || $has_body),
						0 + $global
					)
				};
				if ($has_body) {
					if (grep { is_incomplete_struct($_) } ($fun_type->get('ret_type'), $fun_type->get('param_types')->@*)) {
						die "fundef with incomplete struct type: $name";
					}
					for (my $i = 0; $i < @$params; $i++) {
						$symbol_table{$params->[$i]} = { type => $fun_type->get('param_types')->[$i], attrs => ATT_LocalAttrs };
					}
					check_type($body, $node);
				}
			},
			AST_VarDeclaration => sub($name, $init, $type, $storage) {
				validate_type_specifier($type);
				die "void var" if $type->is('T_Void');
				if (defined($init) && !is_complete($type) && !$storage->is('STOR_Extern')) {
					die "defining variable of incomplete type: $name";
				}
				###### file scope var
				if (is_ADT($parent_node, 'AST_Program')) {
					if (defined $init) {
						check_init_type($init, $type); # TODO slo by dat na jedno misto?
					}
					my $init_val = (defined $init)
						? INI_Initial([ get_initial_value($init) ])
						: is_ADT($storage, 'STOR_Extern') ? INI_NoInitializer : INI_Tentative;
					my $global = not is_ADT($storage, 'STOR_Static');

					if (exists $symbol_table{$name}) {
						die "already declared as other type: $name" unless (types_equal(get_symbol_attr($name, 'type'), $type));
						if (is_ADT($storage, 'STOR_Extern')) {
							$global = get_symbol_attr($name, 'global');
						} elsif (get_symbol_attr($name, 'global') != $global) {
							die "conflicting linkage, var $name";
						}

						my $prev_init = get_symbol_attr($name, 'init_val');
						if ($prev_init->is('INI_Initial')) {
							die "conflicting file scope var definitions: $name " if ($init_val->is('INI_Initial'));
							$init_val = $prev_init;
						} elsif (!$init_val->is('INI_Initial') && $prev_init->is('INI_Tentative')) {
							$init_val = INI_Tentative;
						}
					}
					$symbol_table{$name} = {
						type => $type,
						attrs => ATT_StaticAttrs($init_val, 0 + $global)
					};
					###### local var
				} else {
					die "local var with incomplete type" unless is_complete($type);
					if (is_ADT($parent_node, 'AST_ForInitDeclaration') && defined($storage)) {
						die "for loop header var $name declaration with storage class";
					}
					if (is_ADT($storage, 'STOR_Extern')) {
						die "initializing local extern variable" if (defined $init);
						if (exists $symbol_table{$name}) {
							die "already declared as other type: $name" unless (types_equal(get_symbol_attr($name, 'type'), $type));
						} else {
							$symbol_table{$name} = {
								type => $type,
								attrs => ATT_StaticAttrs(INI_NoInitializer, 1)
							};
						}
					} elsif (is_ADT($storage, 'STOR_Static')) {
						if (defined $init) {
							check_init_type($init, $type);
						} else {
							$init = zero_initializer($type);
						}
						my $init_val = INI_Initial([ get_initial_value($init) ]);
						$symbol_table{$name} = {
							type => $type,
							attrs => ATT_StaticAttrs($init_val, 0)
						};
					} else {
						$symbol_table{$name} = {
							type => $type,
							attrs => ATT_LocalAttrs
						};
						check_init_type($init, $type) if (defined $init);
					}
				}
			},
			AST_StructDeclaration => sub($tag, $members) {
				return unless (@$members);
				die "duplicate struct declaration: $tag" if (exists($type_table{$tag}));
				die "duplicate members" if do {
					my %h = map { ($_->{name}, 1) } @$members;
					keys(%h) != @$members
				};
				die "member of incomplete type" if grep { !is_complete($_->{type}) } @$members;
				die "member of incomplete array type" if grep { is_array_of_incomplete($_) } @$members;
				my ($struct_alignment, $struct_size) = (1, 0);
				my @m_entries;
				for my $m (@$members) {
					my $m_alignment = alignment_of($m->get('type'));
					my $m_offset = align_to($struct_size, $m_alignment);
					push @m_entries, { name => $m->get('name'), type => $m->get('type'), offset => $m_offset };
					$struct_alignment = $m_alignment > $struct_alignment ? $m_alignment : $struct_alignment;
					$struct_size = $m_offset + size_of($m->get('type'));
				}
				$struct_size = align_to($struct_size, $struct_alignment);
				$type_table{$tag} = {
					size => $struct_size,
					alignment => $struct_alignment,
					members => { '*' => \@m_entries,
						(map { ($_->{name}, $_) } @m_entries) }
				};
			},
			AST_FunctionCall => sub($name, $args, $dummy_type) {
				my ($param_types, $ret_type) = (get_symbol_attr($name, 'type'))->values_in_order('T_FunType');
				die "incomplete return type: $name" if is_incomplete_struct($ret_type);
				die "wrong number of args: $name" if (@$param_types != @$args);
				while (my ($i, $arg) = each @$args) {
					$arg = check_type_and_decay($arg);
					$args->[$i] = convert_as_if_by_assignment($arg, $param_types->[$i]);
				}
				$node->set('type', $ret_type);
			},
			AST_For => sub($init, $cond, $post, $body, $label) {
				check_type($_, $node) for ($init, $cond, $post, $body);
				$init->match({
					AST_ForInitExpression => sub($expr) {
						die "wtf" if (defined($expr) && is_incomplete_struct($expr->get('type')));
					},
					default => sub {;}
				});
				die "cond expr must be scalar" if (defined($cond) && !is_scalar($cond->get('type')));
			},
			'AST_If, AST_While, AST_DoWhile' => sub {
				check_type($_, $node) for $node->values_in_order();
				my $cond = $node->get('cond');
				die "cond expr must be scalar" if (defined($cond) && !is_scalar($cond->get('type')));
			},
			AST_Var => sub($name, $dummy_type) {
				my $type = get_symbol_attr($name, 'type');
				die "is not var: $name" if ($type->is('T_FunType'));
				$node->set('type', $type);
			},
			AST_ConstantExpr => sub($const, $type) { ; },
			AST_Cast => sub($expr, $type) {
				die "cant cast $expr to array: $type" if ($type->is('T_Array'));
				validate_type_specifier($type);
				$expr = check_type_and_decay($expr);
				my $expr_type = $expr->get('type');
				if (($expr_type->is('T_Double') && $type->is('T_Pointer'))
					|| ($expr_type->is('T_Pointer') && $type->is('T_Double'))) {
					die "cant convert $expr to $type";
				}
				if ($type->is('T_Void') || (is_scalar($type) && is_scalar($expr_type))) {
					$node->set('expr', $expr, 'type', $type);
				} else {
					die "bad cast $expr_type -> $type";
				}
			},
			AST_Unary => sub($op, $expr, $dummy_type) {
				$expr = check_type_and_decay($expr);
				my $expr_type = $expr->get('type');
				die "must be scalar expr" unless (is_scalar($expr_type));
				$op->match({
					AST_Complement => sub {
						die "cant complement $expr_type" if ($expr_type->is('T_Double', 'T_Pointer'));
						if (is_character($expr_type)) {
							$expr = convert_type($expr, T_Int);
							$expr_type = T_Int;
						}
					},
					AST_Negate => sub {
						die "cant negate $expr_type" if ($expr_type->is('T_Pointer'));
						if (is_character($expr_type)) {
							$expr = convert_type($expr, T_Int);
							$expr_type = T_Int;
						}
					},
					AST_Not => sub {
						$expr_type = T_Int;
					}
				});
				$node->set('expr', $expr, 'type', $expr_type);
			},
			AST_Binary => sub($op, $e1, $e2, $dummy_type) {
				($e1, $e2) = map { check_type_and_decay($_) } ($e1, $e2);
				my ($t1, $t2) = map { $_->get('type') } ($e1, $e2);
				die "must be scalar" unless (is_scalar($t1, $t2));
				my $is_pointer_op = $t1->is('T_Pointer') || $t2->is('T_Pointer');
				$op->match({
					AST_Add => sub {
						if ($is_pointer_op == 0) {
							die "cant add $e1 $e2" unless (is_arithmetic($t1, $t2));
							my $common_type = get_common_type($t1, $t2);
							$node->set('expr1', convert_type($e1, $common_type), 'expr2', convert_type($e2, $common_type), 'type', $common_type);
						} elsif (is_pointer_to_complete($t1) && is_integer($t2)) {
							$node->set('expr1', $e1, 'expr2', convert_type($e2, T_Long), 'type', $t1);
						} elsif (is_integer($t1) && is_pointer_to_complete($t2)) {
							$node->set('expr1', convert_type($e1, T_Long), 'expr2', $e2, 'type', $t2);
						} else {
							die "cant add $e1 and $e2";
						}
					},
					AST_Subtract => sub {
						if ($is_pointer_op == 0) {
							die "cant sub $e1 $e2" unless (is_arithmetic($t1, $t2));
							my $common_type = get_common_type($t1, $t2);
							$node->set('expr1', convert_type($e1, $common_type), 'expr2', convert_type($e2, $common_type), 'type', $common_type);
						} elsif (is_pointer_to_complete($t1) && is_integer($t2)) {
							$node->set('expr1', $e1, 'expr2', convert_type($e2, T_Long), 'type', $t1);
						} elsif (is_pointer_to_complete($t1) && $t1 eq $t2) {
							$node->set('expr1', $e1, 'expr2', $e2, 'type', T_Long);
						} else {
							die "cant subtract $e1 and $e2";
						}
					},
					'AST_Multiply, AST_Divide, AST_Remainder' => sub {
						die "cant $op $e1 $e2" unless (is_arithmetic($t1, $t2));
						my $common_type = get_common_type($t1, $t2);
						die "cant apply '%' to double" if ($common_type->is('T_Double') && $op->is('AST_Remainder'));
						$node->set('expr1', convert_type($e1, $common_type), 'expr2', convert_type($e2, $common_type), 'type', $common_type);
					},
					'AST_And, AST_Or' => sub {
						$node->set('expr1', $e1, 'expr2', $e2, 'type', T_Int);
					},
					'AST_Equal, AST_NotEqual' => sub {
						my $common_type = $is_pointer_op
							? get_common_pointer_type($e1, $e2)
							: is_arithmetic($t1, $t2)
							? get_common_type($t1, $t2)
							: die "bad types $t1 $t2";
						$node->set('expr1', convert_type($e1, $common_type), 'expr2', convert_type($e2, $common_type), 'type', T_Int);
					},
					'AST_LessThan, AST_LessOrEqual, AST_GreaterThan, AST_GreaterOrEqual' => sub {
						if ($is_pointer_op && ($t1 eq $t2)) {
							$node->set('expr1', $e1, 'expr2', $e2, 'type', T_Int);
						} elsif (is_arithmetic($t1, $t2)) {
							my $common_type = get_common_type($t1, $t2);
							$node->set('expr1', convert_type($e1, $common_type), 'expr2', convert_type($e2, $common_type), 'type', T_Int);
						} else {
							die "cant $op \n\t$e1\n\t$e2";
						}
					},
					default => sub {
						die "missing case for $op";
					}
				});
			},
			AST_Assignment => sub($lhs, $rhs, $dummy_type) {
				$lhs = check_type_and_decay($lhs);
				die "$lhs not lvalue" unless is_lval($lhs);
				$rhs = check_type_and_decay($rhs);
				$node->set('lhs', $lhs,
					'rhs', convert_as_if_by_assignment($rhs, $lhs->get('type')),
					'type', $lhs->get('type'));
			},
			AST_Conditional => sub($cond, $then, $else, $dummy_type) {
				($cond, $then, $else) = map { check_type_and_decay($_) } ($cond, $then, $else);
				my ($cond_type, $then_type, $else_type) = ($cond->get('type'), $then->get('type'), $else->get('type'));
				die "must be scalar" unless (is_scalar($cond_type));
				if ($then_type->is('T_Struct') && $else_type->is('T_Struct')
					&& $then_type->get('tag') ne $else_type->get('tag')) {
					die "different structures:\n\t$then_type\n\t$else_type";
				}
				my $common_type = $then_type->is('T_Pointer') || $else_type->is('T_Pointer')
					? get_common_pointer_type($then, $else)
					: get_common_type($then_type, $else_type);
				$node->set('cond', $cond,
					'then', convert_type($then, $common_type),
					'else', convert_type($else, $common_type),
					'type', $common_type);
			},
			AST_Return => sub($expr) {
				if (defined $expr) {
					die "void fun return val" if ($current_fun_ret_type->is('T_Void'));
					$expr = check_type_and_decay($expr);
					$node->set('expr', convert_as_if_by_assignment($expr, $current_fun_ret_type));
				} else {
					die "missing return expr" unless ($current_fun_ret_type->is('T_Void'));
				}
			},
			AST_Dereference => sub($expr, $dummy_type) {
				$expr = check_type_and_decay($expr);
				$expr->get('type')->match({
					T_Pointer => sub($to_type) {
						die "cant dereference ptr to void" if $to_type->is('T_Void');
						die "cant dereference ptr to incomplete struct" if is_incomplete_struct($to_type);
						$node->set('expr', $expr, 'type', $to_type);
					},
					default => sub { die "cant dereference $expr" }
				});
			},
			AST_AddrOf => sub($expr, $dummy_type) {
				die "$expr not lvalue" unless is_lval($expr);
				check_type($expr, $node);
				$node->set('type', T_Pointer($expr->get('type')));
			},
			AST_Subscript => sub($expr1, $expr2, $dummy_type) {
				my ($e1, $e2) = map { check_type_and_decay($_) } ($expr1, $expr2);
				my ($t1, $t2) = map { $_->get('type') } ($e1, $e2);
				if (is_pointer_to_complete($t1) && is_integer($t2)) {
					$e2 = convert_type($e2, T_Long);
					$node->set('expr1', $e1, 'expr2', $e2, 'type', $t1->get('to_type'));
				} elsif (is_integer($t1) && is_pointer_to_complete($t2)) {
					$e1 = convert_type($e1, T_Long);
					$node->set('expr1', $e1, 'expr2', $e2, 'type', $t2->get('to_type'));
				} else {
					die "bad operands for subscript: \n\t$e1\n\t$e2";
				}
			},
			AST_SizeOf => sub($expr, $dummy_type) {
				check_type($expr);
				die "size of incomplete type" if (is_incomplete_struct($expr->get('type')));
				$node->set('type', T_ULong);
			},
			AST_SizeOfT => sub($of_type, $type) {
				validate_type_specifier($type);
				die "size of incomplete type $type" if is_incomplete_struct($type);
				$node->set('type', T_ULong);
			},
			AST_String => sub($val, $type) { ; },
			AST_Dot => sub($struct, $member, $dummy_type) {
				check_type_and_decay($struct);
				$struct->get('type')->match({
					T_Struct => sub($tag) {
						my $struct_entry = $type_table{$tag} // die "no struct $tag";
						my $member_entry = $struct_entry->{members}{$member} // die "no member $member";
						$node->set('type', $member_entry->{type});
					},
					default => sub { die "accessing non-structure $struct" }
				});
			},
			AST_Arrow => sub($pointer, $member, $dummy_type) {
				check_type_and_decay($pointer);
				die "not pointer $pointer" unless ((my $p_type = $pointer->get('type'))->is('T_Pointer'));
				$p_type->get('to_type')->match({
					T_Struct => sub($tag) {
						my $struct_entry = $type_table{$tag} // die "no struct $tag";
						my $member_entry = $struct_entry->{members}{$member} // die "no member $member";
						$node->set('type', $member_entry->{type});
					},
					default => sub { die "not pointing to struct: $p_type" }
				});
			},
			default => sub {
				check_type($_, $node) for $node->values_in_order();
			}
		});
	} elsif (ref($node) eq 'ARRAY') {
		check_type($_, $parent_node) for $node->@*;
	}
}

sub check_init_type {
	my ($init, $target_type) = @_;
	$init->match({
		AST_SingleInit => sub($expr, $dummy_type) {
			if ($target_type->is('T_Array') && $expr->is('AST_String')) {
				die "must be array of chars" unless (is_character($target_type->get('elem_type')));
				die "too many chars" if (length($expr->get('val')) > $target_type->get('size'));
			} else {
				$expr = check_type_and_decay($expr);
				$init->set('expr', convert_as_if_by_assignment($expr, $target_type));
			}
		},
		AST_CompoundInit => sub($inits, $dummy_type) {
			$target_type->match({
				T_Array => sub($elem_type, $size) {
					die "too many vals in compound init: @{[ @$inits ]}" if (@$inits > $size);
					check_init_type($_, $elem_type) for (@$inits);
					push(@$inits, zero_initializer($elem_type)) while (@$inits < $size);
				},
				T_Struct => sub($tag) {
					my $struct_entry = $type_table{$tag} // die "no struct '$tag'";
					die "too many inits for '$tag'\n\t@$inits" if (@$inits > $struct_entry->{members}{'*'}->@*);
					my @member_entries = $struct_entry->{members}{'*'}->@*;
					for (my $i = 0; $i < @member_entries; $i++) {
						my $member_type = $member_entries[$i]->{type};
						if ($i < @$inits) {
							check_init_type($inits->[$i], $member_type);
						} else {
							push(@$inits, zero_initializer($member_type));
						}
					}
				},
				default => sub {
					die "cant initialize scalar $target_type with compound init $init";
				}
			});
		}
	});
	$init->set('type', $target_type);
}

sub get_initial_value {
	my $ast_init = shift;
	return $ast_init->get('type')->match({
		AST_Struct => sub($tag) {
			die "cant init struct with single init" if ($ast_init->is('AST_SingleInit'));
			my $struct_entry = $type_table{$tag};
			die "too many inits" if ($struct_entry->{members}{'*'}->@* < $ast_init->get('inits')->@*);
			my @inits;
			my $current_offset = 0;
			while (my ($idx, $init) = each $ast_init->get('inits')->@*) {
				my $member_entry = $struct_entry->{members}{'*'}[$idx];
				if (my $offset_diff = $member_entry->{offset} - $current_offset) {
					push @inits, SI_ZeroInit($offset_diff);
				}
				push @inits, get_initial_value($init);
				$current_offset = $member_entry->{offset} + size_of($member_entry->get('type'));
			}
			if (my $size_diff = $struct_entry->{size} - $current_offset) {
				push @inits, SI_ZeroInit($size_diff);
			}
			@inits;
		},
		default => sub {
			map {
				my ($init_expr, $init_type) = $_->values_in_order('AST_SingleInit');
				while ($init_expr->is("AST_Cast")) {
					$init_expr = $init_expr->get('expr');
				}
				$init_expr->match({
					AST_ConstantExpr => sub($const, $const_type) { get_static_init($const, $init_type) },
					AST_String => sub($str, $str_type) {
						if ($init_type->is('T_Array')) {
							get_static_init($str, $init_type);
						} elsif ($init_type->is('T_Pointer')) {
							my $name = ".string_const_" . $main::global_counter++;
							$symbol_table{$name} = {
								type => T_Array(T_Char, length($str) + 1),
								attrs => ATT_ConstantAttrs(SI_StringInit($str, 1))
							};
							get_static_init($str, $init_type, $name);
						} else {
							die "wtf";
						}
					},
					default => sub {
						die "initializer is not a constant: $init_expr"
					}
				});
			} flatten_init($ast_init);
		}
	});
}

sub zero_initializer {
	my $type = shift;
	return $type->match({
		T_Array => sub($elem_type, $size) {
			AST_CompoundInit([ map { zero_initializer($elem_type) } (1 .. $size) ], $type);
		},
		T_Struct => sub($tag) {
			my $struct_entry = $type_table{$tag} // die "no struct $tag";
			AST_CompoundInit([ map { zero_initializer($_->{type}) } ($struct_entry->{members}{'*'}->@*) ], $type);
		},
		default => sub {
			AST_SingleInit(AST_ConstantExpr(create_const($type, 0), $type), $type)
		}
	});
}

sub check_type_and_decay {
	my $expr = shift;
	check_type($expr, undef);
	return $expr->get('type')->match({
		T_Array => sub($elem_type, $size) {
			return AST_AddrOf($expr, T_Pointer($elem_type));
		},
		T_Struct => sub($tag) {
			exists($type_table{$tag}) ? $expr : die "invalid use of incomplete structure";
		},
		default => $expr
	});
}

sub get_symbol_attr {
	my ($symbol, $attr_name) = @_;
	die "bad symbol $symbol" unless exists $symbol_table{$symbol};
	return ($attr_name eq 'type')
		? $symbol_table{$symbol}->{type}
		: $symbol_table{$symbol}->{attrs}->get($attr_name);
}

sub is_lval {
	return shift()->match({
		'AST_Var, AST_Dereference, AST_Subscript, AST_String, AST_Arrow' => 1,
		'AST_Dot' => sub($struct, $member, $type) {
			is_lval($struct);
		},
		default => 0
	});
}

#3# LOOP LABELING ###
sub label_loops {
	my ($node, $current_label) = @_;
	if ($node isa 'ADT::ADT') {
		if ($node->is('AST_While', 'AST_DoWhile', 'AST_For')) {
			$current_label = "_loop_" . $::global_counter++;
			$node->set('label', $current_label);
		} elsif ($node->is('AST_Break', 'AST_Continue')) {
			$node->set('label', $current_label // die("'" . $node->{':tag'} . "' outside loop"));
			return;
		}
		label_loops($_, $current_label) for $node->values_in_order();
	} elsif (ref($node) eq 'ARRAY') {
		label_loops($_, $current_label) for $node->@*;
	}
}

1;
