import UIKit
import WebKit
import MozcFlickShared

/// Native opt-ins and answers; detailed timelines/topologies are served by the research dashboard.
final class ResearchViewController: UITableViewController {
    private let state = NarrativeState()
    private var status = "拠点と行動パターン（タスク）を区別して確認します。候補の名前は本人が付けられます。推定方式と利用可能な機能はサーバー側の設定に従います。"
    private var candidate: ProposalCandidate?
    init() { super.init(style: .insetGrouped) }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad(); title = "生活の気づき"
        NotificationCenter.default.addObserver(self, selector: #selector(openNotification), name: ResearchNotificationCoordinator.openQuestion, object: nil)
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        ResearchEventOutbox().flush(baseURL: state.backendBaseURL)
        openNotification()
    }
    override func numberOfSections(in tableView: UITableView) -> Int { 3 }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { [4,5,2][section] }
    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? { ["お天気分を記録", "収集と質問の設定", "状態・傾向・行動パターン"][section] }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if section == 0 { return "天気は気分の4分類です。疲労の点数とは別に記録します。" }
        if section == 1 { return "GPSは使用しません。拠点・行動パターンの確認も1日の質問上限に含みます。通知と背景の実行時刻はiOSにより制限されます。" }
        return status
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .value1, reuseIdentifier: nil)
        let p = WorkflowPreferences.current
        if indexPath.section == 0 { cell.textLabel?.text = WeatherMood.allCases[indexPath.row].label }
        if indexPath.section == 1 {
            let labels = ["自動質問", "質問通知", "休憩などの提案", "1日の質問上限", "質問の間隔（分）"]
            cell.textLabel?.text = labels[indexPath.row]
            if indexPath.row < 3 {
                let control = UISwitch(); control.tag = indexPath.row
                control.isOn = [state.narrativeEnabled,p.notificationsEnabled,p.interventionsEnabled][indexPath.row]
                control.addTarget(self, action: #selector(toggle(_:)), for: .valueChanged); cell.accessoryView = control
            } else {
                cell.accessoryType = .disclosureIndicator
                if indexPath.row == 3 { cell.detailTextLabel?.text = "\(p.dailyLimit)回（提案\(p.interventionLimit)回まで）" }
                if indexPath.row == 4 { cell.detailTextLabel?.text = "\(p.gapMinutes)分" }
            }
        }
        if indexPath.section == 2 { cell.textLabel?.text = indexPath.row == 0 ? "今の質問に回答" : "履歴・傾向・トポロジーを見る"; cell.accessoryType = .disclosureIndicator }
        return cell
    }
    @objc private func toggle(_ control: UISwitch) {
        var p = WorkflowPreferences.current
        switch control.tag {
        case 0: state.narrativeEnabled = control.isOn
        case 1: ResearchNotificationCoordinator.shared.setEnabled(control.isOn)
        default: p.interventionsEnabled = control.isOn; WorkflowPreferences.current = p
        }
        ResearchNotificationCoordinator.shared.cancelDisallowed()
        ResearchWorkflow.syncPreferences(); tableView.reloadData()
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        tableView.deselectRow(at: indexPath, animated: true)
        if indexPath.section == 0 {
            let mood = WeatherMood.allCases[indexPath.row]
            let saved = ResearchWorkflow.emit(kind: "weather_mood", payload: ["weather": .string(mood.rawValue)])
            status = saved ? "\(mood.label)を保存しました。通信できるときに同期します。" : "保存できませんでした。もう一度お試しください。"
            tableView.reloadData()
        } else if indexPath.section == 1 {
            if indexPath.row == 3 { choose(title: "1日の質問上限", values: [2,3,4,6,8,10,12]) { n in var p = WorkflowPreferences.current; p.dailyLimit = n; p.interventionLimit = min(2,n); WorkflowPreferences.current = p } }
            if indexPath.row == 4 { choose(title: "質問の間隔（分）", values: [30,60,90,120]) { n in var p = WorkflowPreferences.current; p.gapMinutes = n; WorkflowPreferences.current = p } }
        } else if indexPath.row == 0 { fetchQuestion() }
        else { navigationController?.pushViewController(ResearchWebViewController(), animated: true) }
    }
    private func choose(title: String, values: [Int], update: @escaping (Int) -> Void) {
        let alert = UIAlertController(title: title, message: nil, preferredStyle: .alert)
        values.forEach { n in alert.addAction(UIAlertAction(title: String(n), style: .default) { _ in update(n); ResearchWorkflow.syncPreferences(); self.tableView.reloadData() }) }
        alert.addAction(UIAlertAction(title: "キャンセル", style: .cancel)); present(alert, animated: true)
    }
    private func fetchQuestion() {
        ResearchEventOutbox().flush(baseURL: state.backendBaseURL) { _ in
            ResearchAPIClient(baseURL: self.state.backendBaseURL).fetchProposal(
                participantID: self.state.participantID, source: self.state.proposalDataSource) { candidate in
                guard let candidate = candidate else { self.status = "今の質問はありません。天気は上の4種類からいつでも記録できます。"; self.tableView.reloadData(); return }
                self.show(candidate)
            }
        }
    }
    @objc private func openNotification() {
        let defaults = UserDefaults(suiteName: AppConfig.appGroupID)
        guard presentedViewController == nil, let data = defaults?.data(forKey: "research.notificationQuestion"),
              let q = try? NarrativeJSON.decoder.decode(PendingQuestion.self, from: data) else { return }
        defaults?.removeObject(forKey: "research.notificationQuestion")
        if q.expiresAt.map({ $0 > Date() }) ?? true {
            show(ProposalCandidate(question: q, isPreview: false))
        } else { fetchQuestion() }
    }
    private func show(_ candidate: ProposalCandidate) {
        guard presentedViewController == nil, state.narrativeEnabled else { return }
        if !candidate.isPreview && candidate.question.isStaleTaskCheck(in: state) { return }
        if !candidate.isPreview && candidate.question.isAdaptiveSupport && !WorkflowPreferences.current.interventionsEnabled { return }
        var q = candidate.question; q.questionShownAt = Date()
        self.candidate = ProposalCandidate(question: q, isPreview: candidate.isPreview)
        if !candidate.isPreview {
            ResearchPresentation.record(q)
            ResearchWorkflow.questionState(q, "shown")
        }
        if q.kind == .currentState || q.kind == .nightReflection {
            let form = ResearchAssessmentViewController(daily: q.kind == .nightReflection, assessmentTitle: q.adaptiveAssessmentTitle) { [weak self] values in
                guard let self = self else { return false }
                if let values = values {
                    let data = try? JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
                    return self.save(value: q.kind == .currentState ? "current_state" : "daily_reflection", text: data.flatMap { String(data: $0, encoding: .utf8) })
                } else if !candidate.isPreview { ResearchWorkflow.questionState(q, "deferred") }
                self.candidate = nil
                return true
            }
            present(UINavigationController(rootViewController: form), animated: true)
            return
        }
        let alert = UIAlertController(title: candidate.isPreview ? "お天気分・プレビュー" : "お天気分",
                                      message: q.prompt, preferredStyle: .alert)
        for option in q.options {
            alert.addAction(UIAlertAction(title: option.label, style: .default) { _ in
                self.save(value: option.value)
            })
        }
        alert.addAction(UIAlertAction(title: candidate.isPreview ? "閉じる" : "あとで", style: .cancel) { _ in
            if !candidate.isPreview { ResearchWorkflow.questionState(q, "deferred") }
            self.candidate = nil
        })
        present(alert, animated: true)
    }
    @discardableResult
    private func save(value: String, text: String? = nil) -> Bool {
        guard let candidate = candidate else { return false }
        let q = candidate.question
        if candidate.isPreview {
            self.candidate = nil
            status = "プレビューを閉じました。回答は保存・送信されません。"
            tableView.reloadData()
            return true
        }
        if q.isStaleTaskCheck(in: state) {
            self.candidate = nil
            status = "この質問の受付は終了しました。"
            tableView.reloadData()
            return true
        }
        guard ResearchWorkflow.annotate(q, value: value),
              NarrativeRepositoryHub(baseURL: state.backendBaseURL).save(NarrativeEvent.make(from: q,
            answer: QuestionAnswer(label: value, freeText: text), typing: nil, answeredAt: Date(), source: "parent_app")) else {
            status = "回答を保存できませんでした。空き容量を確認して、もう一度お試しください。"
            tableView.reloadData()
            return false
        }
        if q.kind == .taskCheck { state.markAnsweredRequest(q.id) }
        self.candidate = nil; status = "回答を保存しました。"; tableView.reloadData()
        return true
    }
}

final class ResearchWebViewController: UIViewController, WKNavigationDelegate {
    private var loadedIdentity: String?
    override func loadView() {
        let web = WKWebView(); web.navigationDelegate = self; view = web; title = "生活の気づき"
        NotificationCenter.default.addObserver(self, selector: #selector(reloadForDataSource),
                                               name: ProposalDataSource.didChangeNotification, object: nil)
        loadInsightsIfNeeded(force: true)
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        loadInsightsIfNeeded(force: false)
    }
    @objc private func reloadForDataSource() {
        guard viewIfLoaded?.window != nil else { return }
        loadInsightsIfNeeded(force: true)
    }
    private func loadInsightsIfNeeded(force: Bool) {
        let state = NarrativeState()
        let identity = "\(state.backendBaseURL)|\(state.participantID)|\(state.proposalDataSource.rawValue)"
        guard force || identity != loadedIdentity,
              let root = URL(string: state.backendBaseURL),
              var components = URLComponents(url: root.appendingPathComponent("research/\(state.participantID)/insights"),
                                             resolvingAgainstBaseURL: false),
              let web = view as? WKWebView else { return }
        components.queryItems = [URLQueryItem(name: "data_mode", value: state.proposalDataSource.serverDataMode)]
        guard let url = components.url else { return }
        loadedIdentity = identity
        web.load(URLRequest(url: url))
    }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let alert = UIAlertController(title: "接続できません", message: "サーバーの起動とTailscale接続を確認してください。", preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "閉じる", style: .default)); present(alert, animated: true)
    }
}

/// One scrollable form avoids stacking UIAlertControllers between scale answers.
final class ResearchAssessmentViewController: UITableViewController {
    private let daily: Bool
    private let assessmentTitle: String?
    private let done: ([String: Int]?) -> Bool
    private var values: [String: Int] = [:]
    init(daily: Bool, assessmentTitle: String? = nil, done: @escaping ([String: Int]?) -> Bool) {
        self.daily = daily; self.assessmentTitle = assessmentTitle; self.done = done; super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func viewDidLoad() {
        super.viewDidLoad(); title = assessmentTitle ?? (daily ? "今日全体の状態" : "今の状態")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: "あとで", style: .plain, target: self, action: #selector(cancel))
        navigationItem.rightBarButtonItem = UIBarButtonItem(title: "保存", style: .done, target: self, action: #selector(save))
        tableView.rowHeight = UITableView.automaticDimension
    }
    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { StateAssessment.keys.count }
    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        if assessmentTitle == "休憩前の状態" { return "未回答の項目は欠測として保存します。全5項目が揃った場合にのみ休憩提案へ進みます。" }
        return "選ばなかった項目は未回答として保存します。"
    }
    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .default, reuseIdentifier: nil)
        let label = UILabel(); label.numberOfLines = 0; label.font = .preferredFont(forTextStyle: .body)
        label.text = StateAssessment.names[indexPath.row] + "（" + (indexPath.row == 0 ? "1：とても悪い／5：とても良い" : indexPath.row == 3 ? "1：とても低い／5：とても高い" : "1：まったくない／5：とても強い") + "）"
        let control = UISegmentedControl(items: ["1","2","3","4","5"]); control.tag = indexPath.row
        control.accessibilityLabel = label.text; control.selectedSegmentIndex = (values[StateAssessment.keys[indexPath.row]].map { $0 - 1 }) ?? UISegmentedControl.noSegment
        control.addTarget(self, action: #selector(selectValue(_:)), for: .valueChanged)
        let stack = UIStackView(arrangedSubviews: [label, control]); stack.axis = .vertical; stack.spacing = 12; stack.translatesAutoresizingMaskIntoConstraints = false
        cell.contentView.addSubview(stack)
        NSLayoutConstraint.activate([stack.topAnchor.constraint(equalTo: cell.contentView.topAnchor, constant: 16), stack.bottomAnchor.constraint(equalTo: cell.contentView.bottomAnchor, constant: -16), stack.leadingAnchor.constraint(equalTo: cell.contentView.leadingAnchor, constant: 16), stack.trailingAnchor.constraint(equalTo: cell.contentView.trailingAnchor, constant: -16)])
        return cell
    }
    @objc private func selectValue(_ sender: UISegmentedControl) { values[StateAssessment.keys[sender.tag]] = sender.selectedSegmentIndex + 1 }
    @objc private func cancel() { if done(nil) { dismiss(animated: true) } }
    @objc private func save() {
        guard done(values) else {
            let alert = UIAlertController(title: "回答を保存できませんでした", message: "入力した値は残っています。空き容量を確認して、もう一度保存してください。", preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "閉じる", style: .cancel))
            present(alert, animated: true)
            return
        }
        dismiss(animated: true)
    }
}
