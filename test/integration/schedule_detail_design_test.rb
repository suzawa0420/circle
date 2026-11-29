require 'test_helper'
require_relative '../support/chat_records'

class ScheduleDetailDesignTest < ActionDispatch::IntegrationTest
  self.fixture_table_names = []
  include ChatRecords

  setup do
    travel_to Time.zone.local(2026, 10, 13, 12)
    create_chat_records
    @circle.update!(recruitment: '初心者歓迎', unique_id: 'schedule-detail-test')
    @circle.event.update!(ruby: 'basketball')
    @schedule = @circle.schedules.create!(day: '2026-10-13', title: '駒込・田端（文京区）でバスケ',
      venue: '駒込／田端', time_s: '18:30', time_e: '21:30', cost: '男性1,500円／女性1,000円',
      member_venue: '非公開体育館', venue_address: '非公開住所', recruitment_numbers: 10,
      note: '<div>シューズを持参してください。<script>alert(1)</script><a href="javascript:alert(1)">危険なリンク</a></div>')
  end

  teardown { travel_back }

  test 'title image and essential facts share one card with the original inquiry link' do
    get user_schedule_path(@circle, @schedule)
    assert_response :success
    assert_select '.schedule-detail__title', text: @schedule.title
    assert_select '.cb-destination__grid > .schedule-detail__hero.cb-destination__main + .schedule-detail__host.cb-destination__side + .schedule-detail__content.cb-destination__main + .schedule-detail__follow-up.cb-destination__side', count: 1
    assert_select '.schedule-detail__host .schedule-detail__contact[data-circle-inquiry-click]', count: 1
    assert_select '.schedule-detail__content .schedule-detail__contact--secondary[data-circle-inquiry-click]', count: 1
    assert_select '.schedule-detail__card > .schedule-detail__heading + .schedule-detail__image + .schedule-detail__summary', count: 1
    assert_select '.schedule-detail__image img[src="/images/events/basketball.jpg"][fetchpriority="high"]'
    assert_select '.schedule-detail__facts', text: /18:30–21:30.*駒込／田端.*男性1,500円／女性1,000円/m
    assert_select '.schedule-detail__contact[data-circle-inquiry-click]', count: 2
    assert_select '.schedule-detail__section .schedule-detail__body ~ .schedule-detail__contact', text: /この活動について問い合わせる/
    assert_select '.schedule-detail__organizer[href=?]', circle_path(@circle)
    assert_select '.schedule-detail__body', text: /シューズを持参/
    assert_select '.schedule-detail__body script', count: 0
    assert_select '.schedule-detail__body a[href^="javascript:"]', count: 0
    assert_not_includes response.body, '非公開体育館'
    assert_not_includes response.body, '非公開住所'
    assert_select '.schedule-detail__management', count: 0
  end

  test 'public activity list leads to the redesigned detail and both inquiry links disappear when recruitment is closed' do
    get user_schedules_path(@circle), params: { month: '2026-10', date: '2026-10-13' }
    assert_response :success
    card = css_select('.schedule-calendar__events a.schedule-calendar__event').sole
    assert_equal user_schedule_path(@circle, @schedule), card['href']

    get card['href']
    assert_response :success
    assert_select '.schedule-detail__host a[href=?]', user_schedules_path(@circle)
    assert_select '.schedule-detail__contact', count: 2

    @circle.update!(switch: '募集終了')
    get card['href']
    assert_response :success
    assert_select '.schedule-detail__contact', count: 0
    assert_select '.schedule-detail__host a[href=?]', user_schedules_path(@circle)
  end

  test 'uploaded announcement image is used intact instead of the common sport image' do
    File.open(Rails.root.join('public/images/events/basketball.jpg')) do |file|
      @schedule.top_image = file
      @schedule.save!
    end
    get user_schedule_path(@circle, @schedule)
    assert_response :success
    assert_select '.schedule-detail__image img[src=?]', @schedule.top_image.url
    assert_select '.schedule-detail__image img[src="/images/events/basketball.jpg"]', count: 0
    assert_select '.schedule-detail__image .cb-circle-cover-disclosure', count: 0
  ensure
    @schedule.top_image.remove!
  end

  test 'uploaded organizer header used on the event detail is not a default image' do
    @circle.update_column(:pic_header, 'registered-circle-header.jpg')
    get user_schedule_path(@circle, @schedule)
    assert_response :success
    assert_select '.schedule-detail__image img[src*="registered-circle-header.jpg"]', count: 1
    assert_select '.schedule-detail__image .cb-circle-cover-disclosure', count: 0
  end

  test 'public participant guides preserve their article carousel, images and affiliate disclosure' do
    guide = Column.create!(title: 'バスケの持ち物', text: 'シューズの選び方', publication_status: 'published',
      audience: 'participant', event: @circle.event, affiliate: true)
    guide.update_column(:image, 'shoes.jpg')
    Column.create!(title: '初参加の準備', text: 'ウェアの準備', publication_status: 'published', audience: 'participant')

    get user_schedule_path(@circle, @schedule)
    assert_response :success
    assert_select '#schedule-participant-guides > .column-guide-links--carousel h2', text: '参加前に、持ち物をそろえよう'
    assert_select '#schedule-participant-guides .column-guide-links__track[tabindex="0"][role="region"] > a', count: 2
    assert_select '#schedule-participant-guides a[href=?] img[src*="shoes.jpg"]', column_path(guide), count: 1
    assert_select '#schedule-participant-guides a[href=?] .column-guide-links__meta', column_path(guide), text: /広告を含む記事/
  end

  test 'availability respects Japanese clock times and does not load participant records' do
    NameSchedule.insert_all!([{ schedule_id: @schedule.id, answer: 1, created_at: Time.current, updated_at: Time.current }])
    @schedule.update!(recruitment_numbers: 1)
    records = Hash.new(0)
    ActiveSupport::Notifications.subscribed(->(*args) { p = args.last; records[p[:class_name]] += p[:record_count] }, 'instantiation.active_record') do
      get user_schedule_path(@circle, @schedule)
    end
    assert_select '.schedule-detail__status.status-full', text: '満員'
    assert_equal 0, records['NameSchedule']
    @schedule.update!(recruitment_numbers: 3)
    get user_schedule_path(@circle, @schedule)
    assert_select '.schedule-detail__status.status-few', text: '残りわずか'
    travel_to Time.zone.local(2026, 10, 13, 22)
    get user_schedule_path(@circle, @schedule)
    assert_select '.schedule-detail__status.status-ended', text: '開催終了'
    @schedule.update!(recruitment: '中止')
    get user_schedule_path(@circle, @schedule)
    assert_select '.schedule-detail__status.status-cancelled', text: '中止'
  end

  test 'owner operations remain available and limited detail keeps private venue information' do
    post admin_user_session_path, params: { admin_user: { email: @owner.email, password: 'test-password-123' } }
    get user_schedule_path(@circle, @schedule)
    assert_select '.schedule-detail__management-preview a[href=?]', manage_user_schedule_path(@circle, @schedule)
    get manage_user_schedule_path(@circle, @schedule)
    assert_select '.event-management a[href=?]', edit_user_schedule_path(@circle, @schedule)
    assert_select '.event-management a[href=?]', duplicate_user_schedule_path(@circle, @schedule)
    get "/schedules/#{@circle.unique_id}/#{@schedule.id}"
    assert_response :success
    assert_select '.secret_schedule', count: 1
    assert_includes response.body, '非公開体育館'
    assert_includes response.body, '非公開住所'
  end

  test 'the public, member and organizer event overview preserves safe Trix heading and blocks' do
    @schedule.update!(note: '<h1>持ち物</h1><ul><li>シューズ</li></ul><blockquote>初参加歓迎</blockquote><pre>時間厳守</pre><div>詳細 https://example.test/info</div><div>候補 <a href="javascript:alert(1)">リンク</a><img src="https://untrusted.example/pixel" onerror="alert(1)"></div>')
    post admin_user_session_path, params: { admin_user: { email: @owner.email, password: 'test-password-123' } }
    [user_schedule_path(@circle, @schedule), "/schedules/#{@circle.unique_id}/#{@schedule.id}", manage_user_schedule_path(@circle, @schedule)].each do |location|
      get location
      assert_response :success
      assert_select '.schedule-note h3', text: '持ち物'
      assert_select '.schedule-note ul li', text: 'シューズ'
      assert_select '.schedule-note blockquote', text: '初参加歓迎'
      assert_select '.schedule-note pre', text: '時間厳守'
      assert_select '.schedule-note a[href="https://example.test/info"]'
      assert_select '.schedule-note img, .schedule-note a[href^="javascript:"]', count: 0
    end
  end

  test 'legacy plain notes preserve newlines and link URLs' do
    @schedule.update!(note: "一行目\n二行目\n\n参考リンク https://example.test/info")
    get user_schedule_path(@circle, @schedule)
    assert_response :success
    assert_select '.schedule-note p', count: 2
    assert_select '.schedule-note p br', count: 1
    assert_select '.schedule-note a[href="https://example.test/info"]'
  end


  test 'event editor and saving reject embedded media without removing cover upload' do
    @schedule.update!(note: '<h1>見出し</h1><img src="https://untrusted.example/image.jpg"><action-text-attachment sgid="example"></action-text-attachment>')
    post admin_user_session_path, params: { admin_user: { email: @owner.email, password: 'test-password-123' } }
    get edit_user_schedule_path(@circle, @schedule)
    assert_response :success
    description = css_select('input#event-description').sole['value']
    assert_includes description, '<h1>見出し</h1>'
    assert_not_includes description, '<img'
    assert_not_includes description, 'action-text-attachment'
    assert_select 'input[type=file][name="schedule[top_image]"]'
    patch user_schedule_path(@circle, @schedule), params: { schedule: { note: '<div><em>新しい本文</em><img src="https://untrusted.example/again.jpg"><figure data-trix-attachment="{}"></figure></div>' } }
    assert_response :redirect
    assert_includes @schedule.reload.note, '<em>新しい本文</em>'
    assert_not_includes @schedule.note, 'untrusted.example'
    assert_not_includes @schedule.note, 'data-trix-attachment'
  end

end
