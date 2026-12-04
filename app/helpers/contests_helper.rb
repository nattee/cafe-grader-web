module ContestsHelper
  def mode_to_class(mode = GraderConfiguration.get('system.mode'))
    case mode
    when 'standard'
      'success'
    when 'contest'
      'warning'
    when 'indv-contest'
      'warning'
    when 'analysis'
      'info'
    else
      'danger'
    end
  end

  def mode_to_text(mode = GraderConfiguration.get('system.mode'))
    case mode
    when 'standard'
      'Normal'
    when 'contest'
      'Contest'
    when 'indv-contest'
      'Individual Contest'
    when 'analysis'
      'Analysis'
    else
      'Unrecognized!!!'
    end
  end

  # The turbo-confirm message of the "Finish open vivas" button. After the
  # bell: the plain question. While the contest still runs for anyone
  # (Contest#running_for_anyone?): a JSON message whose confirm_text makes the
  # confirm dialog ask for the contest name (initialize_controller), because
  # finishing then cuts students off mid-interview and a contest viva allows
  # one session a day (design 2026-12-04-phone-exam-ops).
  def finish_open_vivas_confirm(contest, open_count, now: Time.zone.now)
    unless contest.running_for_anyone?(now)
      return "Finish #{pluralize(open_count, 'open viva session')}? Answered sessions are sent to grading; greeting-only sessions are archived."
    end

    ends = contest.window_ends_at
    until_text = ends.to_date == now.to_date ? ends.strftime('%H:%M') : ends.strftime('%-d %b %H:%M')
    name = ERB::Util.html_escape(contest.name)
    inside = contest.students_in_their_window(now)
    who = if inside.zero?
            # the window is held open by a disabled row's extra time or a start offset
            '<strong>No enabled student is inside their own exam time</strong>, but the contest window is still open'
          else
            "<strong>#{pluralize(inside, 'student')} #{inside == 1 ? 'is' : 'are'} still in their exam time</strong>"
          end
    body = "<p>#{who} (until #{until_text}, extra time included). This would finish #{pluralize(open_count, 'open viva session')}.</p>" \
           "<p>Finishing now ends their interviews mid-way: answered sessions are graded as they stand, and a student cannot start again unless you click <em>Allow another attempt</em> for them.</p>" \
           "<p>Safer: end the contest first — set its stop time on the Edit page — then finish.</p>" \
           "<p>To finish anyway, type the contest name <code>#{name}</code>:</p>"
    # title and body are inserted as HTML by the dialog; confirm_text is compared, never inserted
    {title: "Contest #{name} is still running", body: body, confirm_text: contest.name, confirm_label: 'Finish now'}.to_json
  end
end
