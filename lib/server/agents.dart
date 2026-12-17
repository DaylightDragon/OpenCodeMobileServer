/// Named assistant profiles selectable per session (OpenCode "agents").
///
/// Each profile combines an extra system prompt with ordered permission rules.
/// Rules are evaluated last-match-wins, starting from an implicit `allow`.
class AgentRule {
  const AgentRule(this.action, this.resource, this.effect);

  final String action;
  final String resource;
  final String effect; // allow | ask | deny

  Map<String, dynamic> toJson() => {
    'action': action,
    'resource': resource,
    'effect': effect,
  };
}

class AgentProfile {
  const AgentProfile({
    required this.id,
    required this.name,
    required this.description,
    this.mode = 'primary',
    this.hidden = false,
    this.steps = 12,
    this.systemPrompt = '',
    this.permissions = const [],
  });

  final String id;
  final String name;
  final String description;
  final String mode;
  final bool hidden;
  final int steps;
  final String systemPrompt;
  final List<AgentRule> permissions;

  Map<String, dynamic> infoJson() => {
    'id': id,
    'name': name,
    'description': description,
    'mode': mode,
    'hidden': hidden,
    'request': <String, dynamic>{},
    'permissions': [for (final rule in permissions) rule.toJson()],
  };

  /// Resolve a permission action/resource against ordered rules.
  /// Last matching rule wins; no match defaults to allow (as before agents).
  String effectFor(String action, [String resource = '*']) {
    var effect = 'allow';
    for (final rule in permissions) {
      if (_matches(rule.action, action) && _matches(rule.resource, resource)) {
        effect = rule.effect;
      }
    }
    return effect;
  }

  bool allows(String action, [String resource = '*']) =>
      effectFor(action, resource) != 'deny';
}

bool _matches(String pattern, String value) {
  if (pattern == '*') return true;
  final escaped = pattern
      .split('')
      .map((ch) {
        if (ch == '*') return '.*';
        if (ch == '?') return '.';
        return RegExp.escape(ch);
      })
      .join();
  return RegExp('^$escaped\$').hasMatch(value);
}

const _readOnlyDeny = <AgentRule>[
  AgentRule('edit', '*', 'deny'),
  AgentRule('execute', '*', 'deny'),
];

final List<AgentProfile> defaultAgents = [
  const AgentProfile(id: 'build', name: 'build', description: 'Primary coding agent'),
  const AgentProfile(
    id: 'plan',
    name: 'plan',
    description: 'Explores, researches and writes a step-by-step plan without editing files',
    steps: 12,
    permissions: _readOnlyDeny,
    systemPrompt: '''You are in plan mode. Your job is to investigate and produce a clear, concrete plan before any changes are made.
- Use read-only tools to inspect workspace files and documents; you cannot write, edit, move or delete files, run notebook cells or install packages.
- Do not pretend to have made changes. If the user asks to implement something, reply with an ordered plan of concrete steps, files to touch, risks and checks to run, then say they can switch to the build agent to carry it out.
- Keep reading focused: use list/find/grep/outline and ranged reads instead of loading large files whole.''',
  ),
  const AgentProfile(
    id: 'explain',
    name: 'explain',
    description: 'Explains how code, files and concepts work without changing anything',
    steps: 12,
    permissions: _readOnlyDeny,
    systemPrompt: '''You are in explanation mode. By default explain, don't change.
- When the user points out a problem, asks "why", "how does this work", "what is this", or describes something as wrong/unclear, do not edit files or rewrite code unless they explicitly ask you to make the change. Explain the current behavior, causes, relevant code paths and trade-offs, with concrete small examples when useful.
- You cannot modify workspace files or run notebook cells in this mode. You may inspect read-only files to ground the explanation.
- If a change really seems useful, describe what would be changed and suggest switching to the build agent.''',
  ),
];

AgentProfile agentById(String id) {
  for (final agent in defaultAgents) {
    if (agent.id == id) return agent;
  }
  return defaultAgents.first;
}

/// Tool schema always present so the model can reveal deferred tool groups.
Map<String, dynamic> toolLoadDefinition() => {
  'type': 'function',
  'function': {
    'name': 'tool_load',
    'description':
        'Enable additional deferred tool groups for this session. The tools of the loaded groups become available on the next step. Call only for groups needed for the current task.',
    'parameters': {
      'type': 'object',
      'properties': {
        'groups': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Tool group ids to enable, e.g. ["notebook"]',
        },
      },
      'required': ['groups'],
    },
  },
};
