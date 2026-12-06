use effect::workflow::Durable;
use effect::workflow;

fn main() {
    let _: Durable<usize, (), ()> = workflow! {
        let value = async { 1usize }?;
        value
    };
}
