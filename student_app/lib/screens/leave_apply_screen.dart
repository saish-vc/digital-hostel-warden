import 'package:flutter/material.dart';

import '../models/leave_draft.dart';
import '../services/api.dart';
import '../services/voice_input.dart';
import '../widgets/voice_listen_sheet.dart';

typedef CapabilityLoader = Future<bool> Function();

typedef LeaveDraftLoader = Future<LeaveDraft> Function({
  required String transcript,
  required String locale,
  required DateTime referenceNow,
  required int timezoneOffsetMinutes,
});

typedef LeaveSubmitter = Future<Map<String, dynamic>> Function({
  required String type,
  required String reason,
  required String destination,
  String? emergencyContact,
  required DateTime departureTime,
  required DateTime expectedReturn,
});

/// Form for a new leave request. Mirrors `POST /leaves`: type, reason,
/// destination, optional emergency contact, departure and expected return.
///
/// Optional voice assistance (M2A) only pre-fills this form. The student
/// always reviews the highlighted fields and taps Submit themselves; there is
/// no automatic submission path from voice.
class LeaveApplyScreen extends StatefulWidget {
  const LeaveApplyScreen({
    super.key,
    this.voice,
    this.loadCapability,
    this.loadDraft,
    this.submitLeave,
  });

  /// Injectable for tests; production uses on-device TinyASR with OS fallback.
  final VoiceInput? voice;

  /// Injectable for widget tests; production uses [ApiService].
  final CapabilityLoader? loadCapability;
  final LeaveDraftLoader? loadDraft;
  final LeaveSubmitter? submitLeave;

  @override
  State<LeaveApplyScreen> createState() => _LeaveApplyScreenState();
}

class _LeaveApplyScreenState extends State<LeaveApplyScreen> {
  static const _types = <String, String>{
    'DAY_OUTING': 'Day outing',
    'NIGHT_OUT': 'Night out',
    'HOME_VISIT': 'Home visit',
    'MEDICAL': 'Medical',
  };

  final _formKey = GlobalKey<FormState>();
  final _reasonController = TextEditingController();
  final _destinationController = TextEditingController();
  final _contactController = TextEditingController();

  late final VoiceInput _voice = widget.voice ?? VoiceInput();

  String _type = 'DAY_OUTING';
  late DateTime _departure;
  late DateTime _expectedReturn;
  bool _submitting = false;

  bool _voiceCapable = false;
  bool _voiceLoading = false;
  bool _hasDraft = false;
  final Set<String> _voiceFilled = <String>{};
  Set<String> _missingFields = <String>{};
  String? _clarification;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    // A whole hour from now, rounded down to the minute: the backend rejects
    // a return that is not strictly after departure, and pickers are easier to
    // reason about on clean values.
    _departure = DateTime(now.year, now.month, now.day, now.hour + 1, 0);
    _expectedReturn = _departure.add(const Duration(hours: 4));
    _checkVoiceCapability();
  }

  @override
  void dispose() {
    _reasonController.dispose();
    _destinationController.dispose();
    _contactController.dispose();
    super.dispose();
  }

  Future<void> _checkVoiceCapability() async {
    if (!VoiceInput.isSupported) return;
    try {
      final enabled = await (widget.loadCapability ?? ApiService.aiVoiceDraftCapability)();
      if (!mounted) return;
      setState(() => _voiceCapable = enabled);
    } catch (_) {
      if (!mounted) return;
      setState(() => _voiceCapable = false);
    }
  }

  Future<void> _startVoice() async {
    if (_submitting || _voiceLoading) return;

    final transcript = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: const Color(0xFF111827),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => VoiceListenSheet(voice: _voice),
    );

    final trimmed = transcript?.trim() ?? '';
    if (trimmed.isEmpty || !mounted) return;
    await _requestDraft(trimmed);
  }

  Future<void> _requestDraft(String transcript) async {
    setState(() => _voiceLoading = true);

    try {
      final now = DateTime.now();
      final draft = await (widget.loadDraft ?? ApiService.draftLeave)(
        transcript: transcript,
        locale: _voice.backendLocale,
        referenceNow: now,
        timezoneOffsetMinutes: now.timeZoneOffset.inMinutes,
      );
      if (!mounted) return;
      _applyDraft(draft);
    } on ApiException catch (error) {
      if (!mounted) return;
      final message = switch (error.statusCode) {
        429 => 'Voice is receiving a lot of requests. Please type the form or try again in a minute.',
        503 || 403 || 404 =>
          'Voice assist is not available right now. Please fill the form manually.',
        _ => 'Could not prepare a voice draft. Please fill the form manually or try again.',
      };
      _showError(message);
    } catch (_) {
      _showError('Could not prepare a voice draft. Please fill the form manually or try again.');
    } finally {
      if (mounted) setState(() => _voiceLoading = false);
    }
  }

  void _applyDraft(LeaveDraft draft) {
    if (!draft.hasAnyField &&
        draft.missingFields.isEmpty &&
        draft.clarification == null) {
      _showError(
        'Could not prepare a voice draft. Please fill the form manually or try again.',
      );
      return;
    }

    final previousVoiceFilled = Set<String>.of(_voiceFilled);
    setState(() {
      _hasDraft = true;
      _voiceFilled.clear();
      _missingFields = draft.missingFields.toSet();
      _clarification = draft.clarification;

      if (draft.type != null) {
        _type = draft.type!;
        _voiceFilled.add('type');
      } else if (previousVoiceFilled.contains('type')) {
        // A previous voice draft chose the type; the new one did not hear it.
        _type = 'DAY_OUTING';
      }

      if (draft.destination != null) {
        _destinationController.text = draft.destination!;
        _voiceFilled.add('destination');
      } else if (previousVoiceFilled.contains('destination')) {
        _destinationController.clear();
      }

      if (draft.reason != null) {
        _reasonController.text = draft.reason!;
        _voiceFilled.add('reason');
      } else if (previousVoiceFilled.contains('reason')) {
        _reasonController.clear();
      }

      if (draft.emergencyContact != null) {
        _contactController.text = draft.emergencyContact!;
        _voiceFilled.add('emergencyContact');
      } else if (previousVoiceFilled.contains('emergencyContact')) {
        _contactController.clear();
      }

      if (draft.departureTime != null) {
        _departure = draft.departureTime!;
        _voiceFilled.add('departureTime');
      } else if (previousVoiceFilled.contains('departureTime')) {
        final now = DateTime.now();
        _departure = DateTime(now.year, now.month, now.day, now.hour + 1, 0);
      }

      if (draft.expectedReturn != null) {
        _expectedReturn = draft.expectedReturn!;
        _voiceFilled.add('expectedReturn');
      } else if (previousVoiceFilled.contains('expectedReturn')) {
        _expectedReturn = _departure.add(const Duration(hours: 4));
      }
    });
  }

  /// Clears the voice highlight once the student edits a field themselves.
  void _markEdited(String field) {
    if (!_voiceFilled.contains(field) && !_missingFields.contains(field)) return;
    setState(() {
      _voiceFilled.remove(field);
      _missingFields = _missingFields.where((name) => name != field).toSet();
      if (_missingFields.isEmpty) _clarification = null;
    });
  }

  Future<DateTime?> _pickDateTime(DateTime initial) async {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final initialDay = DateTime(initial.year, initial.month, initial.day);
    // Keep the picker range inclusive of a voice-filled date, which may be
    // further than 60 days out (or the early hours of today).
    final firstDate = initialDay.isBefore(today) ? initialDay : today;
    var lastDate = today.add(const Duration(days: 60));
    if (initialDay.isAfter(lastDate)) lastDate = initialDay;
    final safeInitial = initialDay.isBefore(firstDate)
        ? firstDate
        : initialDay.isAfter(lastDate)
            ? lastDate
            : initialDay;

    final date = await showDatePicker(
      context: context,
      initialDate: safeInitial,
      // The backend rejects a departure in the past; the picker should not
      // offer yesterday in the first place.
      firstDate: firstDate,
      lastDate: lastDate,
    );
    if (date == null || !mounted) return null;

    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null) return null;

    return DateTime(date.year, date.month, date.day, time.hour, time.minute);
  }

  Future<void> _pickDeparture() async {
    final picked = await _pickDateTime(_departure);
    if (picked == null || !mounted) return;
    var adjustedReturn = false;
    setState(() {
      _departure = picked;
      // Keep the return after departure instead of silently submitting an
      // invalid pair the server would reject with a 400.
      if (!_expectedReturn.isAfter(_departure)) {
        _expectedReturn = _departure.add(const Duration(hours: 4));
        adjustedReturn = true;
      }
    });
    _markEdited('departureTime');
    if (adjustedReturn) _markEdited('expectedReturn');
  }

  Future<void> _pickReturn() async {
    final picked = await _pickDateTime(_expectedReturn);
    if (picked == null || !mounted) return;
    setState(() => _expectedReturn = picked);
    _markEdited('expectedReturn');
  }

  Future<void> _submit() async {
    if (_submitting || _voiceLoading) return;
    if (!_formKey.currentState!.validate()) return;

    if (!_expectedReturn.isAfter(_departure)) {
      _showError('Expected return must be after departure.');
      return;
    }

    if (_departure.isBefore(DateTime.now().subtract(const Duration(minutes: 1)))) {
      _showError('Departure cannot be in the past.');
      return;
    }

    setState(() => _submitting = true);

    try {
      await (widget.submitLeave ?? ApiService.createLeave)(
        type: _type,
        reason: _reasonController.text.trim(),
        destination: _destinationController.text.trim(),
        emergencyContact: _contactController.text,
        departureTime: _departure,
        expectedReturn: _expectedReturn,
      );

      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Leave request submitted for warden review.')),
      );
      Navigator.of(context).pop(true);
    } on ApiException catch (error) {
      _showError(error.message);
    } catch (_) {
      _showError('Could not reach the hostel server. Try again.');
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red.shade800),
    );
  }

  Widget _draftBanner() {
    final message = _clarification ??
        'Please check the highlighted fields, then tap Submit yourself.';
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: const Color(0xFF1E293B),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: Colors.tealAccent.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.auto_awesome, color: Colors.tealAccent, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Voice draft — review before submitting',
                  style: TextStyle(
                    color: Colors.white,
                    fontWeight: FontWeight.bold,
                    fontSize: 14,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  message,
                  style: const TextStyle(color: Colors.white70, fontSize: 13),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Teal fields were filled from what you said. Amber fields were '
                  'not heard — please fill them. Nothing is submitted until you '
                  'tap Submit.',
                  style: TextStyle(color: Colors.white54, fontSize: 12),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0B1120),
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: const Text('Apply for leave'),
      ),
      body: SafeArea(
        child: Form(
          key: _formKey,
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
            children: [
              const Text(
                'Your warden reviews every request before a gate pass is issued.',
                style: TextStyle(color: Colors.white54, fontSize: 13),
              ),
              if (_voiceCapable) ...[
                const SizedBox(height: 16),
                OutlinedButton.icon(
                  onPressed: _submitting || _voiceLoading ? null : _startVoice,
                  style: OutlinedButton.styleFrom(
                    foregroundColor: Colors.tealAccent,
                    minimumSize: const Size.fromHeight(50),
                    side: BorderSide(
                      color: Colors.tealAccent.withValues(alpha: 0.6),
                    ),
                  ),
                  icon: _voiceLoading
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.mic),
                  label: Text(
                    _voiceLoading ? 'Preparing draft…' : 'Speak to fill (optional)',
                  ),
                ),
                const SizedBox(height: 6),
                const Text(
                  'Voice only fills the form. Check every field and tap Submit yourself.',
                  style: TextStyle(color: Colors.white38, fontSize: 12),
                ),
              ],
              if (_hasDraft) ...[
                const SizedBox(height: 16),
                _draftBanner(),
              ],
              const SizedBox(height: 20),
              DropdownButtonFormField<String>(
                // The voice draft can change the selected type
                // programmatically; FormField only reads `initialValue` when
                // its state is created, so recreate it when the type changes.
                key: ValueKey('leave-type-$_type'),
                initialValue: _type,
                decoration: _decoration('Leave type', field: 'type'),
                dropdownColor: const Color(0xFF111827),
                items: _types.entries
                    .map(
                      (entry) => DropdownMenuItem(
                        value: entry.key,
                        child: Text(entry.value),
                      ),
                    )
                    .toList(),
                onChanged: _submitting
                    ? null
                    : (value) {
                        if (value != null) {
                          setState(() => _type = value);
                          _markEdited('type');
                        }
                      },
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _destinationController,
                textCapitalization: TextCapitalization.sentences,
                onChanged: (_) => _markEdited('destination'),
                decoration: _decoration(
                  'Destination',
                  hint: 'Where are you going?',
                  field: 'destination',
                ),
                validator: (value) =>
                    (value == null || value.trim().isEmpty) ? 'Destination is required' : null,
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _reasonController,
                textCapitalization: TextCapitalization.sentences,
                minLines: 3,
                maxLines: 5,
                onChanged: (_) => _markEdited('reason'),
                decoration: _decoration(
                  'Reason',
                  hint: 'Why do you need this leave?',
                  field: 'reason',
                ),
                validator: (value) =>
                    (value == null || value.trim().isEmpty) ? 'Reason is required' : null,
              ),
              const SizedBox(height: 16),
              TextFormField(
                controller: _contactController,
                keyboardType: TextInputType.phone,
                onChanged: (_) => _markEdited('emergencyContact'),
                decoration: _decoration(
                  'Emergency contact (optional)',
                  hint: 'Defaults to the number on your profile',
                  field: 'emergencyContact',
                ),
              ),
              const SizedBox(height: 24),
              _DateTimeTile(
                label: 'Departure',
                value: _departure,
                voiceFilled: _voiceFilled.contains('departureTime'),
                missing: _missingFields.contains('departureTime'),
                onTap: _submitting ? null : _pickDeparture,
              ),
              if (_departure.isBefore(DateTime.now()))
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    'Departure cannot be in the past.',
                    style: TextStyle(color: Colors.redAccent, fontSize: 13),
                  ),
                ),
              const SizedBox(height: 12),
              _DateTimeTile(
                label: 'Expected return',
                value: _expectedReturn,
                voiceFilled: _voiceFilled.contains('expectedReturn'),
                missing: _missingFields.contains('expectedReturn'),
                onTap: _submitting ? null : _pickReturn,
              ),
              if (!_expectedReturn.isAfter(_departure))
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text(
                    'Return must be after departure.',
                    style: TextStyle(color: Colors.redAccent, fontSize: 13),
                  ),
                ),
              const SizedBox(height: 28),
              FilledButton.icon(
                onPressed: _submitting || _voiceLoading ? null : _submit,
                style: FilledButton.styleFrom(
                  backgroundColor: Colors.red.shade700,
                  foregroundColor: Colors.white,
                  minimumSize: const Size.fromHeight(52),
                ),
                icon: _submitting
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : const Icon(Icons.send),
                label: Text(_submitting ? 'Submitting…' : 'Submit request'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  InputDecoration _decoration(String label, {String? hint, String? field}) {
    var borderColor = const Color(0xFF1F2937);
    String? helper;
    Color? helperColor;

    if (field != null) {
      if (_voiceFilled.contains(field)) {
        borderColor = Colors.tealAccent.withValues(alpha: 0.75);
        helper = 'Filled from voice — please check';
        helperColor = Colors.tealAccent;
      } else if (_missingFields.contains(field)) {
        borderColor = Colors.amber;
        helper = 'Not heard — please fill this in';
        helperColor = Colors.amber;
      }
    }

    return InputDecoration(
      labelText: label,
      hintText: hint,
      helperText: helper,
      helperStyle: helperColor == null
          ? null
          : TextStyle(color: helperColor, fontSize: 12),
      filled: true,
      fillColor: const Color(0xFF111827),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: borderColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: borderColor),
      ),
    );
  }
}

class _DateTimeTile extends StatelessWidget {
  const _DateTimeTile({
    required this.label,
    required this.value,
    this.onTap,
    this.voiceFilled = false,
    this.missing = false,
  });

  final String label;
  final DateTime value;
  final VoidCallback? onTap;
  final bool voiceFilled;
  final bool missing;

  @override
  Widget build(BuildContext context) {
    final borderColor = voiceFilled
        ? Colors.tealAccent.withValues(alpha: 0.75)
        : missing
            ? Colors.amber
            : const Color(0xFF1F2937);
    final helper = voiceFilled
        ? 'Filled from voice — please confirm'
        : missing
            ? 'Not heard — please pick a date and time'
            : null;
    final helperColor = voiceFilled ? Colors.tealAccent : Colors.amber;

    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
        decoration: BoxDecoration(
          color: const Color(0xFF111827),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: borderColor),
        ),
        child: Row(
          children: [
            const Icon(Icons.event, color: Colors.white54),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(label, style: const TextStyle(color: Colors.white54, fontSize: 12)),
                  const SizedBox(height: 2),
                  Text(
                    _format(value),
                    style: const TextStyle(color: Colors.white, fontSize: 16),
                  ),
                  if (helper != null) ...[
                    const SizedBox(height: 4),
                    Text(
                      helper,
                      style: TextStyle(color: helperColor, fontSize: 12),
                    ),
                  ],
                ],
              ),
            ),
            const Icon(Icons.edit_outlined, size: 18, color: Colors.white38),
          ],
        ),
      ),
    );
  }

  static const _months = [
    'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
    'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
  ];

  static String _format(DateTime value) {
    final hour = value.hour.toString().padLeft(2, '0');
    final minute = value.minute.toString().padLeft(2, '0');
    return '${value.day} ${_months[value.month - 1]} ${value.year}, $hour:$minute';
  }
}
