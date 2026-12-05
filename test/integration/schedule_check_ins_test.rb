require 'test_helper'
require_relative '../support/chat_records'

class ScheduleCheckInsTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []
  include ChatRecords

  setup do
    travel_to Time.utc(2026, 11, 21, 15) # 00:00 on November 22 in Japan
    create_chat_records
    @circle.update!(unique_id: 'ordinary-attendance-link')
    @event = event(@circle, '今日のバスケ')
    @yes = answer(@event, '参加予定', 1, comment: '公開しない回答コメント')
    @no = answer(@event, '不参加の人', 0)
    @future = event(@circle, '明日のバスケ', day: '2026-11-23')
    @cancelled = event(@circle, '中止になったバスケ', recruitment: '中止')
    @other_circle = User.create!(@circle.attributes.except('id', 'created_at', 'updated_at', 'unique_id').merge(name: '別サークル'))
    @foreign = event(@other_circle, '別サークルのイベント')
    @foreign_yes = answer(@foreign, '別の参加者', 1)
  end

  teardown { travel_back }

  def event(circle, title, day: '2026-11-22', **attributes)
    circle.schedules.create!(title: title, day: day, venue: '川崎市', member_venue: '非公開の会場', time_s: '10:30', **attributes)
  end

  def answer(schedule, name, status, **attributes)
    schedule.name_schedules.create!(name: Name.create!(name: name), answer: status, **attributes)
  end

  def sign_in(owner = @owner)
    post admin_user_session_path, params: { admin_user: { email: owner.email, password: 'test-password-123' } }
  end

  def token
    @circle.attendance_check_in_token || begin
      @circle.update!(attendance_check_in_token: SecureRandom.urlsafe_base64(24))
      @circle.attendance_check_in_token
    end
  end

  test 'organizer opts in and the same QR is shown on multiple event management pages' do
    assert_nil @circle.attendance_check_in_token
    get manage_attendance_user_schedule_path(@circle, @event)
    assert_response :redirect
    sign_in
    get manage_attendance_user_schedule_path(@circle, @event)
    assert_response :success
    assert_select '[data-attendance-qr]', false
    assert_select '#day-check-ins button', text: '受付QRコードを発行'
    post enable_check_in_user_schedule_path(@circle, @event)
    assert_response :see_other
    key = @circle.reload.attendance_check_in_token
    assert_match(/\A[A-Za-z0-9_-]{32}\z/, key)
    post enable_check_in_user_schedule_path(@circle, @future)
    assert_equal key, @circle.reload.attendance_check_in_token
    get manage_attendance_user_schedule_path(@circle, @future)
    assert_not_includes response.body, key
    assert_select 'a[href=?]', check_in_qr_user_schedule_path(@circle, @future)
    get check_in_qr_user_schedule_path(@circle, @future)
    assert_response :success
    assert_equal 'strict-origin', response.headers['Referrer-Policy']
    assert_select '.check-in-site-header, .check-in-site-footer', count: 0
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_select 'script[src^="http"]', false
    assert_select '[data-attendance-qr][data-url=?]', "https://circle-book.com#{circle_check_in_path(token: key)}"
    assert_select '#check-in-copy[tabindex="0"]', text: "https://circle-book.com#{circle_check_in_path(token: key)}"
    post enable_check_in_user_schedule_path(@circle, @event), params: { reissue: '1' }
    assert_equal key, @circle.reload.attendance_check_in_token
    post enable_check_in_user_schedule_path(@circle, @event), params: { reissue: '1', confirm_reissue: '1' }
    assert_response :see_other
    assert_not_equal key, @circle.reload.attendance_check_in_token
    get circle_check_in_path(token: key)
    assert_response :not_found
  end

  test 'one JST event opens directly, and participant pages show only eligible names' do
    get circle_check_in_path(token: token)
    assert_response :success
    assert_select 'h2', text: @event.title
    assert_participant_brand
    assert_select 'button', text: @yes.name.name
    assert_select 'button', text: @no.name.name, count: 0
    [@yes.comment, @foreign_yes.name.name, @event.member_venue, @future.title, @cancelled.title].each do |private_text|
      assert_not_includes response.body, private_text
    end
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_equal 'noindex, nofollow, noarchive', response.headers['X-Robots-Tag']
    assert_equal 'strict-origin', response.headers['Referrer-Policy']
    assert_equal '/ci?token=[FILTERED]', request.filtered_path
    assert_select 'script', false
  end

  test 'participant list puts pending names first and preserves alphabetical order within each group' do
    @yes.destroy!
    first = answer(@event, 'Aさん', 1)
    second = answer(@event, 'Bさん', 1)
    third = answer(@event, 'Cさん', 1)
    fourth = answer(@event, 'Dさん', 1)
    path = circle_check_in_event_path(@event, token: token)

    post path, params: { name_id: third.name_id }
    post path, params: { name_id: first.name_id }

    [circle_check_in_path(token: token), path].each do |list_path|
      get list_path
      assert_response :success
      assert_select '.check-in-options > li', count: 4 do |rows|
        assert_equal [second, fourth, first, third].map { |answer| answer.name.name }, rows.map { |row| row.text.strip }
      end
    end

    check_in_id = @event.schedule_check_ins.find_by!(name_id: first.name_id).id
    delete path, params: { check_in_id: check_in_id }
    assert_response :see_other
    follow_redirect!
    assert_select '.check-in-options > li', count: 4 do |rows|
      assert_equal [first, second, fourth, third].map { |answer| answer.name.name }, rows.map { |row| row.text.strip }
    end
  end

  test 'multiple JST events are selected by event and closed days do not list participants' do
    second = event(@circle, '午後のバスケ', time_e: '20:00')
    get circle_check_in_path(token: token)
    assert_participant_brand
    assert_select 'a[href=?]', circle_check_in_event_path(second, token: token), text: /午後のバスケ.*20:00.*川崎市/m
    assert_select 'a[href=?]', circle_check_in_event_path(@event, token: token)
    assert_not_includes response.body, @yes.name.name
    travel_to Time.utc(2026, 11, 21, 14, 59)
    get circle_check_in_path(token: token)
    assert_response :success
    assert_participant_brand
    assert_select 'p', text: '本日チェックインを受け付けているイベントはありません。'
    assert_not_includes response.body, @yes.name.name
  end

  test 'choosing one of two same-day events lists only that event’s names' do
    second = event(@circle, '午後のバスケ')
    second_yes = answer(second, '午後だけ来る人', 1)
    get circle_check_in_event_path(second, token: token)
    assert_response :success
    assert_select 'button', text: second_yes.name.name
    assert_not_includes response.body, @yes.name.name
    get circle_check_in_event_path(@event, token: token)
    assert_response :success
    assert_select 'button', text: @yes.name.name
    assert_not_includes response.body, second_yes.name.name
  end

  test 'a day with only a cancelled event shows no names even with valid QR' do
    @event.update!(day: '2026-11-24')
    cancelled_yes = answer(@cancelled, '中止回の参加予定者', 1)
    get circle_check_in_path(token: token)
    assert_response :success
    assert_select 'p', text: '本日チェックインを受け付けているイベントはありません。'
    assert_not_includes response.body, cancelled_yes.name.name
    get circle_check_in_event_path(@cancelled, token: token)
    assert_response :not_found
    assert_not_includes response.body, cancelled_yes.name.name
  end

  test 'confirmation is separate, check-in is idempotent and does not edit RSVP' do
    assert_no_difference('ScheduleCheckIn.count') do
      post confirm_circle_check_in_path(@event, token: token), params: { name_id: @yes.name_id }
      assert_response :success
      assert_select 'h1', text: '名前の確認'
      assert_participant_brand
      assert_select 'button.check-in-submit', text: 'チェックインする'
    end
    assert_difference('ScheduleCheckIn.count', 1) do
      2.times do
        post circle_check_in_event_path(@event, token: token), params: { name_id: @yes.name_id }
        assert_response :success
        assert_select 'h1', text: 'チェックインが完了しました'
        assert_participant_brand
      end
    end
    assert_equal 1, @yes.reload.answer
    @yes.update!(answer: 0)
    assert_equal 1, @event.schedule_check_ins.count
    @yes.destroy!
    assert_equal '参加予定', @event.schedule_check_ins.sole.display_name
    sign_in
    get manage_attendance_user_schedule_path(@circle, @event)
    assert_select '#day-check-ins h3', text: 'チェックイン済み 1名'
    assert_difference('ScheduleCheckIn.count', -1) do
      delete remove_check_in_user_schedule_path(@circle, @event, check_in_id: @event.schedule_check_ins.sole.id)
      assert_response :see_other
    end
  end

  test 'completed names are marked only for the selected event and the mark follows corrections' do
    second = event(@circle, '午後のバスケ')
    second.name_schedules.create!(name: @yes.name, answer: 1)
    pending = answer(@event, '受付前の人', 1)
    get circle_check_in_event_path(@event, token: token)
    assert_select '.attendance-check-in-mark', count: 0

    post circle_check_in_event_path(@event, token: token), params: { name_id: @yes.name_id }
    assert_response :success
    get circle_check_in_event_path(@event, token: token)
    assert_select '.check-in-option-completed strong', text: @yes.name.name
    assert_select '.check-in-option-completed strong + svg[aria-label="チェックイン済み"]', count: 1
    assert_select 'button', text: pending.name.name
    assert_select 'button.check-in-option-completed', text: @yes.name.name
    get circle_check_in_event_path(second, token: token)
    assert_select '.attendance-check-in-mark', count: 0
    assert_select 'button', text: @yes.name.name

    sign_in
    get manage_attendance_user_schedule_path(@circle, @event)
    assert_select '.em-answer-person a + svg[aria-label="チェックイン済み"]', count: 1
    delete remove_check_in_user_schedule_path(@circle, @event, check_in_id: @event.schedule_check_ins.sole.id)
    get circle_check_in_event_path(@event, token: token)
    assert_select '.attendance-check-in-mark', count: 0
    assert_select 'button', text: @yes.name.name
  end

  test 'only the browser that created a check-in can undo it by tapping the name' do
    key = token
    path = circle_check_in_event_path(@event, token: key)
    post path, params: { name_id: @yes.name_id }
    first = @event.schedule_check_ins.sole
    get path
    assert_select 'button.check-in-option-completed[aria-label=?]', "#{@yes.name.name}のチェックインを取り消す"

    other_browser = open_session
    other_browser.get path
    other_browser.assert_select 'div.check-in-option-completed', count: 1
    other_browser.post path, params: { name_id: @yes.name_id }
    other_browser.delete path, params: { check_in_id: first.id }
    other_browser.assert_response :not_found
    assert_equal first.id, @event.schedule_check_ins.sole.id

    assert_difference('ScheduleCheckIn.count', -1) do
      delete path, params: { check_in_id: first.id }
      assert_redirected_to path
    end
    follow_redirect!
    assert_select '.attendance-check-in-mark', count: 0
    assert_equal 1, @yes.reload.answer
    assert @event.reload.check_in_started_at.present?

    other_browser.post path, params: { name_id: @yes.name_id }
    assert_no_difference('ScheduleCheckIn.count') do
      delete path, params: { check_in_id: first.id }
      assert_response :not_found
    end
  end

  test "today's attendance table displays compact reception and sorts only the organizer view by it" do
    @event.update!(time_e: '12:00')
    pending = answer(@event, '受付前の参加者', 1)
    unanswered = answer(@future, '翌日のみ回答', 1)
    @future.name_schedules.create!(name: @yes.name, answer: 1)
    @yes.name.update_columns(updated_at: 1.second.from_now)
    @no.name.update_columns(updated_at: 2.seconds.from_now)
    unanswered.name.update_columns(updated_at: 3.seconds.from_now)
    check_in_path = circle_check_in_event_path(@event, token: token)
    list_path = attendances_path(@circle.unique_id)
    expected_names = ->(*answers) { answers.map { |answer| answer.name.name } }

    post check_in_path, params: { name_id: @yes.name_id }
    assert_response :success
    get list_path
    assert_response :success
    assert_select '.attendance-reception', count: 0
    assert_equal expected_names.call(@yes, pending, @no, unanswered), css_select('thead th a').map(&:text)

    sign_in
    get list_path
    assert_response :success
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_equal expected_names.call(pending, @yes, @no, unanswered), css_select('thead th a').map(&:text)
    assert_select 'p.attendance-guide', text: '当日受付：未＝未受付／済＝受付済み', count: 1
    assert_select '.attendance-reception--done span[aria-hidden]', text: '済', count: 1
    assert_select '.attendance-reception--missing span[aria-hidden]', text: '未', count: 1
    assert_select '.attendance-reception--done .sr-only', text: '受付済み', count: 1

    delete check_in_path, params: { check_in_id: @event.schedule_check_ins.sole.id }
    assert_response :see_other
    get list_path
    assert_equal expected_names.call(@yes, pending, @no, unanswered), css_select('thead th a').map(&:text)
    assert_select '.attendance-reception--missing span[aria-hidden]', text: '未', count: 2
    assert_select '.attendance-reception--done', count: 0

    travel_to Time.utc(2026, 11, 23, 15)
    get list_path
    assert_select '.attendance-reception', count: 0
    assert_equal 1, @yes.reload.answer
  end

  test 'the next ongoing same-day event is the sort reference after an earlier one ends' do
    @event.update!(time_e: '12:00')
    second_event = event(@circle, '午後のバスケ', time_e: '20:00')
    second_event.update!(time_s: '14:00')
    active = answer(second_event, '午後の参加者', 1)
    second_event.name_schedules.create!(name: @yes.name, answer: 0)
    travel_to Time.utc(2026, 11, 22, 3, 1)
    sign_in
    get attendances_path(@circle.unique_id)
    assert_response :success
    assert_equal [active.name.name, @yes.name.name, @no.name.name], css_select('thead th a').map(&:text)
  end

  test 'past attendance shows checked in and missing only to the organizer for tracked non-cancelled events' do
    @event.update!(time_e: '12:00')
    key = token
    pending = answer(@event, '受付記録なし', 1)
    present = @yes.name
    post circle_check_in_event_path(@event, token: key), params: { name_id: present.id }
    assert_response :success
    @yes.destroy! # Keep the historical record after an RSVP is removed.
    present.destroy! # Keep the saved name in the organizer's history, too.
    untracked = event(@circle, '受付未使用', day: '2026-11-21')
    answer(untracked, '従来の開催', 1)
    answer(@cancelled, '中止回', 1)
    @cancelled.update!(time_e: '12:00', check_in_started_at: Time.current)
    zero = event(@circle, '受付ゼロ人', time_e: '12:00')
    answer(zero, '受付ゼロ人の参加予定', 1)

    sign_in
    post record_check_in_usage_user_schedule_path(@circle, zero)
    assert_response :see_other
    archive = attendances_path(@circle.unique_id, archive: 1)
    get archive
    assert_select '.attendance-reception', count: 0
    travel_to Time.utc(2026, 11, 22, 3, 1) # 12:01 in Japan, same day.
    get archive
    assert_response :success
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_select 'thead th span', text: pending.name.name
    assert_select 'thead th span', text: '参加予定'
    assert_select '.attendance-reception--done .sr-only', text: '受付済み', count: 1
    assert_select '.attendance-reception--missing .sr-only', text: '未チェックイン', count: 2
    open_session do |visitor|
      visitor.get archive
      visitor.assert_response :success
      visitor.assert_select '.attendance-reception', count: 0
      visitor.assert_select 'thead th span', text: '参加予定', count: 0
    end
  end

  test 'attendance names use blue, pink and green in member and organizer lists' do
    @yes.name.update!(gender: 1)
    @no.name.update!(gender: 2)
    other = answer(@event, 'その他の参加者', 1)
    other.name.update!(gender: 0)
    unselected = answer(@event, '性別未選択の参加者', 1)
    expected = { @yes.name => 'blue', @no.name => 'pink', other.name => 'green', unselected.name => 'green' }

    get attendances_path(@circle.unique_id)
    assert_response :success
    expected.each { |name, color| assert_select "thead th a.attendance-name--#{color}", text: name.name }

    sign_in
    get manage_attendance_user_schedule_path(@circle, @event)
    assert_response :success
    expected.each { |name, color| assert_select ".em-answer-person a.attendance-name--#{color}", text: name.name }
  end

  test 'future, cancelled, foreign and nonattending submissions are rejected' do
    assert_no_difference('ScheduleCheckIn.count') do
      [[@future, @yes], [@cancelled, @yes], [@foreign, @foreign_yes], [@event, @foreign_yes], [@event, @no]].each do |schedule, attendance|
        post circle_check_in_event_path(schedule, token: token), params: { name_id: attendance.name_id }
        assert_response :not_found
        assert_not_includes response.body, attendance.name.name
      end
    end
  end

  test 'anonymous and unrelated owners cannot enable or correct QR check-ins' do
    check_in = @event.schedule_check_ins.create!(name_id: @yes.name_id, display_name: '参加予定', checked_in_at: Time.current)
    path = remove_check_in_user_schedule_path(@circle, @event, check_in_id: check_in.id)
    delete path
    assert_response :redirect
    other = AdminUser.create!(email: 'unrelated-owner@example.test', password: 'test-password-123', email_verified_at: Time.current)
    User.create!(@circle.attributes.except('id', 'created_at', 'updated_at', 'unique_id').merge(name: '別の主催者', admin_user: other))
    sign_in(other)
    post enable_check_in_user_schedule_path(@circle, @event)
    assert_response :forbidden
    delete path
    assert_response :forbidden
    assert_nil @circle.reload.attendance_check_in_token
    assert ScheduleCheckIn.exists?(check_in.id)
  end

  test 'another organizer cannot view a generated QR or its stored attendance history' do
    check_in = @event.schedule_check_ins.create!(name_id: @yes.name_id, display_name: '保護対象の受付実績', checked_in_at: Time.current)
    key = token
    other = AdminUser.create!(email: 'unrelated-reader@example.test', password: 'test-password-123', email_verified_at: Time.current)
    User.create!(@circle.attributes.except('id', 'created_at', 'updated_at', 'unique_id', 'attendance_check_in_token').merge(name: '別の主催者', admin_user: other))
    sign_in(other)

    get check_in_qr_user_schedule_path(@circle, @event)
    assert_response :forbidden
    assert_not_includes response.body, key

    get manage_attendance_user_schedule_path(@circle, @event)
    assert_not_equal 200, response.status
    assert_not_includes response.body, check_in.display_name
  end

  test 'matching organizer has a prominent check-in link on the existing RSVP page without an event' do
    @circle.schedules.destroy_all
    sign_in
    get attendances_path(@circle.unique_id)
    assert_response :success
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_select 'section[aria-label="メンバーへの共有"] + section[aria-label=?] a[href=?]', '主催者向け当日チェックイン', user_check_in_qr_path(@circle), text: /当日チェックインのQR・URLを表示/
    assert_select 'a[href=?]', new_attendance_path(@circle.unique_id)
    get user_check_in_qr_path(@circle)
    assert_response :success
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_select 'button', text: '受付QRコードを発行'
    assert_select '[data-attendance-qr]', false
    assert_nil @circle.reload.attendance_check_in_token
    post user_check_in_qr_path(@circle)
    assert_redirected_to user_check_in_qr_path(@circle)
    key = @circle.reload.attendance_check_in_token
    assert_match(/\A[A-Za-z0-9_-]{32}\z/, key)
    follow_redirect!
    assert_select '[data-attendance-qr][data-url=?]', "https://circle-book.com#{circle_check_in_path(token: key)}"
    assert_select '#check-in-url-label', text: '当日チェックイン受付URL'
    assert_select '#check-in-copy[role=region][tabindex="0"][aria-labelledby=check-in-url-label]', text: "https://circle-book.com#{circle_check_in_path(token: key)}"
    assert_select '#check-in-url-hint', text: /横にスクロール/
    assert_select 'button', text: '受付URLをコピー'
    assert_select 'a[href=?]', attendances_path(@circle.unique_id), text: '出欠確認に戻る'
    post user_check_in_qr_path(@circle)
    assert_equal key, @circle.reload.attendance_check_in_token
  end

  test 'anonymous members and unrelated organizers keep existing RSVP access but cannot get or issue a QR' do
    key = token
    get attendances_path(@circle.unique_id)
    assert_response :success
    assert_select 'a[href=?]', new_attendance_path(@circle.unique_id)
    assert_select 'a[href=?]', user_check_in_qr_path(@circle), count: 0
    assert_not_includes response.body, key
    get user_check_in_qr_path(@circle)
    assert_response :redirect
    post user_check_in_qr_path(@circle)
    assert_response :redirect
    other = AdminUser.create!(email: 'unrelated-entry@example.test', password: 'test-password-123', email_verified_at: Time.current)
    User.create!(@circle.attributes.except('id', 'created_at', 'updated_at', 'unique_id', 'attendance_check_in_token').merge(name: '別の主催者', admin_user: other))
    sign_in(other)
    get attendances_path(@circle.unique_id)
    assert_response :success
    assert_select 'a[href=?]', new_attendance_path(@circle.unique_id)
    assert_select 'a[href=?]', user_check_in_qr_path(@circle), count: 0
    assert_not_includes response.body, key
    get user_check_in_qr_path(@circle)
    assert_response :forbidden
    assert_includes response.headers['Cache-Control'], 'no-store'
    assert_not_includes response.body, key
    post user_check_in_qr_path(@circle), params: { reissue: '1', confirm_reissue: '1' }
    assert_response :forbidden
    assert_equal key, @circle.reload.attendance_check_in_token
    assert_equal 1, @yes.reload.answer
  end


  test 'browser form submissions work with CSRF enabled and still reject invalid origin or token' do
    sign_in
    original_protection = ActionController::Base.allow_forgery_protection
    original_origin_check = ActionController::Base.forgery_protection_origin_check
    ActionController::Base.allow_forgery_protection = true
    ActionController::Base.forgery_protection_origin_check = true

    get user_check_in_qr_path(@circle)
    assert_equal 'strict-origin', response.headers['Referrer-Policy']
    issuer_csrf = css_select('meta[name=csrf-token]').first['content']
    issuer_origin = request.base_url
    assert_raises(ActionController::InvalidAuthenticityToken) do
      post user_check_in_qr_path(@circle), params: { authenticity_token: issuer_csrf }, headers: { 'Origin' => 'null' }
    end
    assert_nil @circle.reload.attendance_check_in_token
    post user_check_in_qr_path(@circle), params: { authenticity_token: issuer_csrf }, headers: { 'Origin' => issuer_origin }
    assert_response :see_other

    key = @circle.reload.attendance_check_in_token
    get circle_check_in_path(token: key)
    assert_equal 'strict-origin', response.headers['Referrer-Policy']
    guest_csrf = css_select('meta[name=csrf-token]').first['content']
    guest_origin = request.base_url
    assert_raises(ActionController::InvalidAuthenticityToken) do
      post circle_check_in_event_path(@event, token: key), params: { name_id: @yes.name_id, authenticity_token: guest_csrf }, headers: { 'Origin' => 'https://unrelated.example' }
    end
    assert_raises(ActionController::InvalidAuthenticityToken) do
      post circle_check_in_event_path(@event, token: key), params: { name_id: @yes.name_id }, headers: { 'Origin' => guest_origin }
    end
    post confirm_circle_check_in_path(@event, token: key), params: { name_id: @yes.name_id, authenticity_token: guest_csrf }, headers: { 'Origin' => guest_origin }
    assert_response :success
    post circle_check_in_event_path(@event, token: key), params: { name_id: @yes.name_id, authenticity_token: guest_csrf }, headers: { 'Origin' => guest_origin }
    assert_response :success
    assert_equal @yes.name_id, @event.schedule_check_ins.sole.name_id
    registered = @event.schedule_check_ins.sole
    assert_raises(ActionController::InvalidAuthenticityToken) do
      delete circle_check_in_event_path(@event, token: key), params: { check_in_id: registered.id }, headers: { 'Origin' => guest_origin }
    end
    assert ScheduleCheckIn.exists?(registered.id)
    get circle_check_in_event_path(@event, token: key)
    undo_csrf = css_select('meta[name=csrf-token]').first['content']
    delete circle_check_in_event_path(@event, token: key), params: { check_in_id: registered.id, authenticity_token: undo_csrf }, headers: { 'Origin' => guest_origin }
    assert_response :see_other
    assert_not ScheduleCheckIn.exists?(registered.id)
  ensure
    ActionController::Base.allow_forgery_protection = original_protection
    ActionController::Base.forgery_protection_origin_check = original_origin_check
  end


  private

  def assert_participant_brand
    assert_select 'header.check-in-site-header img[src="/images/listing-logo-320-v2.webp"][alt="サークルブック"]'
    assert_select 'header.check-in-site-header + main.check-in-panel + footer.check-in-site-footer', text: /サークルブック/
    assert_select 'script, iframe, img[src^="http"]', count: 0
  end

end
