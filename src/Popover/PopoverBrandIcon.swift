extension PopoverBrand {
    static func pool(_ pool: AntigravityPool) -> Self { pool == .gemini ? .gemini : .claude }
}
