import 'package:analyzer/dart/ast/ast.dart'
    show
        Annotation,
        ArgumentList,
        BooleanLiteral,
        ClassDeclaration,
        ClassMember,
        ConstructorDeclaration,
        ConstructorFieldInitializer,
        ConstructorInitializer,
        DotShorthandConstructorInvocation,
        DotShorthandInvocation,
        DotShorthandPropertyAccess,
        FieldDeclaration,
        FormalParameter,
        FunctionBody,
        GenericFunctionType,
        IndexExpression,
        InstanceCreationExpression,
        InterpolationExpression,
        InterpolationString,
        IsExpression,
        MapLiteralEntry,
        MethodDeclaration,
        MethodInvocation,
        NamedArgument,
        PrefixedIdentifier,
        PrimaryConstructorBody,
        PrimaryConstructorDeclaration,
        PropertyAccess,
        SimpleIdentifier,
        SimpleStringLiteral,
        StringLiteral,
        TypeAnnotation;
import 'package:analyzer/dart/ast/ast.dart' as ast show Expression;
import 'package:analyzer/dart/ast/visitor.dart' show RecursiveAstVisitor;
import 'package:analyzer/dart/constant/value.dart' show DartObject;
import 'package:analyzer/dart/element/element.dart' show FormalParameterElement;
import 'package:analyzer/dart/element/type.dart' show DartType;
import 'package:analyzer_kit/src/enums.dart';
import 'package:analyzer_kit/src/types.dart';
import 'package:code_builder/code_builder.dart';
import 'package:dart_style/dart_style.dart';

part 'code_gen_utils.dart';
part 'code_utils.dart';
part 'string_utils.dart';
part 'sync_utils.dart';

/// Extracts generatable fields from a [ClassDeclaration], including declaring
/// parameters on a primary constructor, body [FieldDeclaration]s, and
/// inherited fields from non-core supertypes.
///
/// Constructor parameter metadata (`isPositional`, `isConstructorParam`) is
/// matched against the primary constructor or the unnamed generative
/// constructor when present.
List<ClassField> extractGeneratableFields(ClassDeclaration declaration) {
  final ctorParamPositional = <String, bool>{};
  final ctorParamTypes = <String, DartType?>{};
  final ctorInitializers = <ConstructorInitializer>[];
  var hasExplicitCtor = false;

  if (declaration.namePart case final PrimaryConstructorDeclaration primary) {
    hasExplicitCtor = true;
    for (final param in primary.formalParameters.parameters) {
      final name = param.name?.lexeme;
      if (name != null) {
        ctorParamPositional[name] = param.isPositional;
        ctorParamTypes[name] = param.declaredFragment?.element.type;
      }
    }
    for (final member in declaration.body.members) {
      if (member is PrimaryConstructorBody) {
        ctorInitializers.addAll(member.initializers);
        break;
      }
    }
  } else {
    for (final member in declaration.body.members) {
      if (member is ConstructorDeclaration &&
          member.factoryKeyword == null &&
          (member.name == null || member.name?.lexeme == 'new')) {
        hasExplicitCtor = true;
        for (final param in member.parameters.parameters) {
          final name = param.name?.lexeme;
          if (name != null) {
            ctorParamPositional[name] = param.isPositional;
            ctorParamTypes[name] = param.declaredFragment?.element.type;
          }
        }
        ctorInitializers.addAll(member.initializers);
        break;
      }
    }
  }

  final fields = <ClassField>[];
  final seenNames = <String>{};

  if (declaration.namePart case final PrimaryConstructorDeclaration primary) {
    for (final param in primary.formalParameters.parameters) {
      if (param.constFinalOrVarKeyword != null && param.name != null) {
        final field = ClassField.fromPrimaryConstructorParameter(param);
        if (field.isGeneratable && seenNames.add(field.name)) {
          fields.add(field);
        }
      }
    }
  }

  final bodyFields = <ClassField>[];
  final bodyFieldTypes = <String, DartType?>{};
  for (final member in declaration.body.members) {
    if (member is FieldDeclaration) {
      final dartType = member.fields.type?.type;
      for (final rawField in ClassField.fromFieldDeclarationAll(member)) {
        if (rawField.isGeneratable && seenNames.add(rawField.name)) {
          bodyFields.add(rawField);
          bodyFieldTypes[rawField.name] = dartType;
        }
      }
    }
  }

  final classEl = declaration.declaredFragment?.element;
  final typeSystem = classEl?.library.typeSystem;
  final bodyFieldNames = {for (final f in bodyFields) f.name};
  final unboundCtorParams = {
    for (final name in ctorParamPositional.keys)
      if (!seenNames.contains(name) && !bodyFieldNames.contains(name)) name,
  };
  final candidateFieldToParam = <String, String>{};
  final paramUseCount = <String, int>{};

  if (hasExplicitCtor &&
      ctorInitializers.isNotEmpty &&
      unboundCtorParams.isNotEmpty) {
    for (final init in ctorInitializers) {
      if (init is! ConstructorFieldInitializer) continue;
      final fieldName = init.fieldName.name;
      if (fieldName.startsWith('_') ||
          !bodyFieldNames.contains(fieldName) ||
          ctorParamPositional.containsKey(fieldName)) {
        continue;
      }
      final collector = _InitializerParamCollector(unboundCtorParams);
      init.expression.accept(collector);
      if (collector.matchedParams.length != 1) continue;

      final paramName = collector.matchedParams.single;
      final fieldType = bodyFieldTypes[fieldName];
      final paramType = ctorParamTypes[paramName];
      if (typeSystem != null &&
          fieldType != null &&
          paramType != null &&
          !typeSystem.isSubtypeOf(fieldType, paramType)) {
        continue;
      }
      candidateFieldToParam[fieldName] = paramName;
      paramUseCount[paramName] = (paramUseCount[paramName] ?? 0) + 1;
    }
  }

  for (final rawField in bodyFields) {
    if (!hasExplicitCtor) {
      fields.add(rawField);
      continue;
    }
    if (ctorParamPositional.containsKey(rawField.name)) {
      fields.add(
        rawField.copyWithConstructorInfo(
          isPositional: ctorParamPositional[rawField.name]!,
          isConstructorParam: true,
        ),
      );
      continue;
    }
    final mappedParam = candidateFieldToParam[rawField.name];
    if (mappedParam != null && paramUseCount[mappedParam] == 1) {
      fields.add(
        rawField.copyWithConstructorInfo(
          isPositional: ctorParamPositional[mappedParam]!,
          isConstructorParam: true,
          constructorParamName: mappedParam,
        ),
      );
    } else {
      fields.add(rawField.copyWithConstructorInfo(isConstructorParam: false));
    }
  }
  if (classEl != null) {
    for (final supertype in classEl.allSupertypes) {
      if (supertype.element.library.isDartCore) continue;
      for (final fieldEl in supertype.element.fields) {
        final name = fieldEl.name;
        if (name == null ||
            fieldEl.isStatic ||
            !fieldEl.isOriginDeclaration ||
            fieldEl.isLate ||
            !seenNames.add(name)) {
          continue;
        }
        fields.add(
          ClassField.fromFieldElement(
            fieldEl,
            isPositional: ctorParamPositional[name] ?? false,
            isConstructorParam:
                !hasExplicitCtor || ctorParamPositional.containsKey(name),
          ),
        );
      }
    }
  }

  return fields;
}

/// Filters [fields] to those not ignored for [feature].
List<ClassField> fieldsForFeature(
  List<ClassField> fields,
  FeatureAnnotation feature,
) => fields.where((f) => !f.ignoredFor.contains(feature)).toList();

/// Returns the named primary constructor name for [declaration] (e.g. `'named'`
/// for `class Foo.named(...)`), or `null` for unnamed or `.new` constructors.
String? extractPrimaryConstructorName(ClassDeclaration declaration) {
  if (declaration.namePart case PrimaryConstructorDeclaration(
    :final constructorName?,
  )) {
    final name = constructorName.name.lexeme;
    return name == 'new' ? null : name;
  }
  return null;
}

/// Returns the generic type argument list for [declaration] (e.g. `'<T, U>'`
/// for `class Box<T, U extends num>`), or `''` if the class is not generic.
String extractTypeArguments(ClassDeclaration declaration) {
  final typeParams = declaration.namePart.typeParameters?.typeParameters;
  if (typeParams == null || typeParams.isEmpty) return '';
  return '<${typeParams.map((p) => p.name.lexeme).join(', ')}>';
}

/// Checks whether a specific code generation [feature] is enabled for [node],
/// either via a direct annotation or via a `CompositeAnnotation` bundle.
bool hasFeatureEnabled(ClassDeclaration node, FeatureAnnotation feature) {
  final config = extractAnnotationConfig(node);
  return switch (feature) {
    .copyWith => config.copyWith,
    .overrideToString => config.overrideToString,
    .overrideEquality => config.overrideEquality,
    .serialize => config.serialize,
    .deserialize => config.deserialize,
  };
}

/// Returns whether the single metadata [annotation] enables [feature]
/// (either directly or by expanding a `CompositeAnnotation`).
bool annotationEnablesFeature(
  Annotation annotation,
  FeatureAnnotation feature,
) {
  if (stringEqualsIgnoreCaseByAscii(
    _annotationSimpleName(annotation),
    feature.name,
  )) {
    return true;
  }

  final constant = annotation.elementAnnotation?.computeConstantValue();
  if (constant == null) return false;

  for (final item in expandAnnotationConstant(constant)) {
    final typeName = item.type?.element?.name;
    if (typeName != null &&
        stringEqualsIgnoreCaseByAscii(typeName, feature.name)) {
      return true;
    }
  }
  return false;
}

/// Retrieves the configured method name for a given [feature] on [node].
/// Returns null if the feature is not enabled.
String? extractFeatureMethodName(
  ClassDeclaration node,
  FeatureAnnotation feature,
  String defaultName,
) {
  final config = extractAnnotationConfig(node);
  return switch (feature) {
    .serialize =>
      config.serialize ? (config.serializeMethodName ?? defaultName) : null,
    .deserialize =>
      config.deserialize ? (config.deserializeMethodName ?? defaultName) : null,
    _ => hasFeatureEnabled(node, feature) ? defaultName : null,
  };
}

/// Parsed annotation configuration for a [ClassDeclaration] in a single pass.
final class const AnnotationConfig({
  final bool hasCompositeAnnotation = false,
  final bool copyWith = false,
  final bool copyWithNullable = false,
  final bool overrideToString = false,
  final bool overrideToStringMultiline = false,
  final bool overrideEquality = false,
  final bool serialize = false,
  final bool deserialize = false,
  final String? serializeMethodName,
  final String? deserializeMethodName,
  final FieldRename serializeFieldRename = .none,
  final FieldRename deserializeFieldRename = .none,
  final bool? deepCollectionEquality,

  /// First metadata [Annotation] node enabling each [FeatureAnnotation] on the
  /// class, populated during [extractAnnotationConfig] to avoid re-evaluating
  /// constant values when reporting diagnostics.
  final Map<FeatureAnnotation, Annotation> annotationNodes = const {},
}) {
  bool get hasAnyFeature =>
      copyWith ||
      overrideToString ||
      overrideEquality ||
      serialize ||
      deserialize;
}

/// Parses all `analyzer_kit` annotations on [node] in a single metadata pass,
/// expanding any `CompositeAnnotation` bundles via their constant values.
AnnotationConfig extractAnnotationConfig(ClassDeclaration node) {
  var hasCompositeAnnotation = false;
  var copyWith = false;
  var copyWithNullable = false;
  var overrideToString = false;
  var overrideToStringMultiline = false;
  var overrideEquality = false;
  bool? deepCollectionEquality;
  var serialize = false;
  String? serializeMethodName;
  FieldRename? serializeFieldRename;
  var deserialize = false;
  String? deserializeMethodName;
  FieldRename? deserializeFieldRename;
  final annotationNodes = <FeatureAnnotation, Annotation>{};

  for (final annotation in node.metadata) {
    final name = _annotationSimpleName(annotation);
    final arguments = annotation.arguments?.arguments;

    if (stringEqualsIgnoreCaseByAscii(name, FeatureAnnotation.copyWith.name)) {
      copyWith = true;
      annotationNodes.putIfAbsent(.copyWith, () => annotation);
      if (arguments != null) {
        for (final arg in arguments) {
          if (arg is NamedArgument && arg.name.lexeme == 'nullable') {
            final expr = arg.argumentExpression;
            if (expr is BooleanLiteral) {
              copyWithNullable = expr.value;
            }
          }
        }
      }
      continue;
    }
    if (stringEqualsIgnoreCaseByAscii(
      name,
      FeatureAnnotation.overrideToString.name,
    )) {
      overrideToString = true;
      annotationNodes.putIfAbsent(.overrideToString, () => annotation);
      if (arguments != null) {
        for (final arg in arguments) {
          if (arg is NamedArgument && arg.name.lexeme == 'multiline') {
            final expr = arg.argumentExpression;
            if (expr is BooleanLiteral) {
              overrideToStringMultiline = expr.value;
            }
          }
        }
      }
      continue;
    }
    if (stringEqualsIgnoreCaseByAscii(
      name,
      FeatureAnnotation.overrideEquality.name,
    )) {
      overrideEquality = true;
      annotationNodes.putIfAbsent(.overrideEquality, () => annotation);
      if (arguments != null) {
        for (final arg in arguments) {
          if (arg is NamedArgument &&
              arg.name.lexeme == 'deepCollectionEquality') {
            final expr = arg.argumentExpression;
            if (expr is BooleanLiteral) {
              deepCollectionEquality = expr.value;
            }
          }
        }
      }
      continue;
    }
    if (stringEqualsIgnoreCaseByAscii(name, FeatureAnnotation.serialize.name)) {
      serialize = true;
      annotationNodes.putIfAbsent(.serialize, () => annotation);
      if (arguments != null) {
        for (final arg in arguments) {
          if (arg is NamedArgument) {
            if (arg.name.lexeme == 'name') {
              serializeMethodName = _extractMethodNameFromExpression(
                arg.argumentExpression,
              );
            } else if (arg.name.lexeme == 'fieldRename') {
              serializeFieldRename = _extractFieldRenameFromExpression(
                arg.argumentExpression,
              );
            }
          }
        }
      }
      continue;
    }
    if (stringEqualsIgnoreCaseByAscii(
      name,
      FeatureAnnotation.deserialize.name,
    )) {
      deserialize = true;
      annotationNodes.putIfAbsent(.deserialize, () => annotation);
      if (arguments != null) {
        for (final arg in arguments) {
          if (arg is NamedArgument) {
            if (arg.name.lexeme == 'name') {
              deserializeMethodName = _extractMethodNameFromExpression(
                arg.argumentExpression,
              );
            } else if (arg.name.lexeme == 'fieldRename') {
              deserializeFieldRename = _extractFieldRenameFromExpression(
                arg.argumentExpression,
              );
            }
          }
        }
      }
      continue;
    }

    // Check if this annotation resolves to a CompositeAnnotation (or any
    // custom constant holding one of the feature annotations).
    final constant = annotation.elementAnnotation?.computeConstantValue();
    if (constant == null) continue;

    if (_isCompositeAnnotation(constant)) {
      hasCompositeAnnotation = true;
    }

    for (final item in expandAnnotationConstant(constant)) {
      final typeName = item.type?.element?.name;
      if (typeName == null) continue;

      if (stringEqualsIgnoreCaseByAscii(
        typeName,
        FeatureAnnotation.copyWith.name,
      )) {
        copyWith = true;
        annotationNodes.putIfAbsent(.copyWith, () => annotation);
        final nullableVal = item.getField('nullable')?.toBoolValue();
        if (nullableVal == true) {
          copyWithNullable = true;
        }
      } else if (stringEqualsIgnoreCaseByAscii(
        typeName,
        FeatureAnnotation.overrideToString.name,
      )) {
        overrideToString = true;
        annotationNodes.putIfAbsent(.overrideToString, () => annotation);
        final multilineVal = item.getField('multiline')?.toBoolValue();
        if (multilineVal == true) {
          overrideToStringMultiline = true;
        }
      } else if (stringEqualsIgnoreCaseByAscii(
        typeName,
        FeatureAnnotation.overrideEquality.name,
      )) {
        overrideEquality = true;
        annotationNodes.putIfAbsent(.overrideEquality, () => annotation);
        deepCollectionEquality ??= item
            .getField('deepCollectionEquality')
            ?.toBoolValue();
      } else if (stringEqualsIgnoreCaseByAscii(
        typeName,
        FeatureAnnotation.serialize.name,
      )) {
        serialize = true;
        annotationNodes.putIfAbsent(.serialize, () => annotation);
        serializeMethodName ??= extractConstantMethodName(item);
        serializeFieldRename ??= _extractConstantFieldRename(item);
      } else if (stringEqualsIgnoreCaseByAscii(
        typeName,
        FeatureAnnotation.deserialize.name,
      )) {
        deserialize = true;
        annotationNodes.putIfAbsent(.deserialize, () => annotation);
        deserializeMethodName ??= extractConstantMethodName(item);
        deserializeFieldRename ??= _extractConstantFieldRename(item);
      }
    }
  }

  return AnnotationConfig(
    hasCompositeAnnotation: hasCompositeAnnotation,
    copyWith: copyWith,
    copyWithNullable: copyWithNullable,
    overrideToString: overrideToString,
    overrideToStringMultiline: overrideToStringMultiline,
    overrideEquality: overrideEquality,
    serialize: serialize,
    deserialize: deserialize,
    serializeMethodName: serialize
        ? (serializeMethodName ?? FeatureMethod.toMap.name)
        : null,
    deserializeMethodName: deserialize
        ? (deserializeMethodName ?? FeatureMethod.fromMap.name)
        : null,
    serializeFieldRename: serializeFieldRename ?? .none,
    deserializeFieldRename: deserializeFieldRename ?? .none,
    deepCollectionEquality: deepCollectionEquality,
    annotationNodes: annotationNodes,
  );
}

FieldRename? _fieldRenameFromEnumName(String? name) => switch (name) {
  'none' => .none,
  'snake' => .snake,
  'kebab' => .kebab,
  'pascal' => .pascal,
  'screamingSnake' => .screamingSnake,
  _ => null,
};

FieldRename? _extractConstantFieldRename(DartObject obj) {
  final frObj = obj.getField('fieldRename');
  if (frObj == null) return null;
  final name = frObj.variable?.name ?? frObj.getField('_name')?.toStringValue();
  final parsed = _fieldRenameFromEnumName(name);
  return parsed == .none ? null : parsed;
}

FieldRename? _extractFieldRenameFromExpression(Object expression) {
  final enumName = switch (expression) {
    DotShorthandPropertyAccess(:final propertyName) => propertyName.name,
    PrefixedIdentifier(:final identifier) => identifier.name,
    SimpleIdentifier(:final name) => name,
    _ => null,
  };
  return _fieldRenameFromEnumName(enumName);
}

String _annotationSimpleName(Annotation annotation) =>
    switch (annotation.name) {
      PrefixedIdentifier(:final identifier) => identifier.name,
      final id => id.name,
    };

bool _isCompositeAnnotation(DartObject obj) =>
    obj.type?.element?.name == 'CompositeAnnotation';

String? _extractMethodNameFromExpression(Object expression) {
  final (String? ctorName, ArgumentList? args) = switch (expression) {
    DotShorthandInvocation(:final memberName, :final argumentList) => (
      memberName.name,
      argumentList,
    ),
    DotShorthandConstructorInvocation(
      :final constructorName,
      :final argumentList,
    ) =>
      (constructorName.name, argumentList),
    MethodInvocation(:final methodName, :final argumentList) => (
      methodName.name,
      argumentList,
    ),
    InstanceCreationExpression(:final constructorName, :final argumentList) => (
      constructorName.name?.name,
      argumentList,
    ),
    _ => (null, null),
  };

  if (ctorName == null) return null;
  if (ctorName == 'custom') {
    final firstArg = args?.arguments.firstOrNull;
    if (firstArg is SimpleStringLiteral) {
      return firstArg.value;
    }
    return null;
  }
  return ctorName;
}

final class _InitializerParamCollector extends RecursiveAstVisitor<void> {
  _InitializerParamCollector(this.candidateParams);

  final Set<String> candidateParams;
  final Set<String> matchedParams = {};

  @override
  void visitSimpleIdentifier(SimpleIdentifier node) {
    if (!node.inDeclarationContext() && candidateParams.contains(node.name)) {
      final parent = node.parent;
      final isNonReference =
          (parent is PrefixedIdentifier && parent.identifier == node) ||
          (parent is PropertyAccess && parent.propertyName == node) ||
          (parent is MethodInvocation && parent.methodName == node);
      if (!isNonReference) {
        final element = node.element;
        if (element == null || element is FormalParameterElement) {
          matchedParams.add(node.name);
        }
      }
    }
    super.visitSimpleIdentifier(node);
  }
}
